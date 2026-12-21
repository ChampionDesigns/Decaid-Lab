import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/device.dart' show ConnectionState;
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/bengle_est_sample.dart'
    show bengleEstSampleBytes;
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1_transport.dart';
import 'package:reaprime/src/models/device/transport/ble_timeout_exception.dart';
import 'package:reaprime/src/models/device/transport/data_transport.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:reaprime/src/services/ble/ble_admission_transport.dart';

import '../../helpers/fake_ble_transport.dart';
import '../../helpers/gated_ble_link.dart';

class _DroppingTimeoutTransport extends FakeBleTransport {
  bool _timedOut = false;
  int estimatorSubscribes = 0;
  int confirmedDisconnectCalls = 0;

  @override
  Future<void> disconnect() async {
    await super.disconnect();
    subscribers.clear();
  }

  @override
  Future<void> disconnectConfirmed() async {
    confirmedDisconnectCalls++;
    subscribers.clear();
  }

  @override
  Future<void> subscribe(
    String serviceUUID,
    String characteristicUUID,
    void Function(Uint8List) callback,
  ) async {
    if (characteristicUUID == Endpoint.estimator.uuid) estimatorSubscribes++;
    await super.subscribe(serviceUUID, characteristicUUID, callback);
  }

  @override
  Future<void> write(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    bool withResponse = true,
    Duration? timeout,
  }) async {
    if (!_timedOut) {
      _timedOut = true;
      throw BleTimeoutException('write');
    }
    await super.write(
      serviceUUID,
      characteristicUUID,
      data,
      withResponse: withResponse,
      timeout: timeout,
    );
  }
}

List<int> _sample(int fill) => List<int>.filled(bengleEstSampleBytes, fill);

int _requestedStateWrites(FakeBleTransport t) => t.writes
    .where((w) => w.characteristicUUID == Endpoint.requestedState.uuid)
    .length;

Future<void> _timeoutWrite(UnifiedDe1Transport de1) async {
  await de1.write(Endpoint.requestedState, Uint8List.fromList([0x02]));
  await Future<void>.delayed(Duration.zero);
}

class _GatedDiscoveryLink extends GatedBleLink {
  Completer<void>? staleDiscoveryGate;
  List<String> staleDiscoveryResult = const [];

  @override
  Future<List<String>> discoverCharacteristics(String serviceUUID) async {
    final gate = staleDiscoveryGate;
    if (gate == null) return super.discoverCharacteristics(serviceUUID);
    staleDiscoveryGate = null;
    await gate.future;
    return staleDiscoveryResult;
  }
}

class _EstimatorSubscribeFailsLink extends GatedBleLink {
  Object? estimatorSubscribeError;
  bool keepListenerOnError = false;

  @override
  Future<void> subscribe(
    String serviceUUID,
    String characteristicUUID,
    void Function(Uint8List) callback,
  ) async {
    final error = estimatorSubscribeError;
    if (characteristicUUID == Endpoint.estimator.uuid && error != null) {
      if (keepListenerOnError) {
        await super.subscribe(serviceUUID, characteristicUUID, callback);
      }
      throw error;
    }
    await super.subscribe(serviceUUID, characteristicUUID, callback);
  }
}

class _LostDeviceLink extends GatedBleLink {
  bool loseOnNextStateSubscribe = false;
  ConnectionState? _lastState;

  @override
  void emitConnectionState(ConnectionState state) {
    if (state == ConnectionState.disconnected &&
        _lastState == ConnectionState.disconnected) {
      return;
    }
    _lastState = state;
    super.emitConnectionState(state);
  }

  @override
  Future<void> subscribe(
    String serviceUUID,
    String characteristicUUID,
    void Function(Uint8List) callback,
  ) async {
    if (loseOnNextStateSubscribe &&
        characteristicUUID == Endpoint.stateInfo.uuid) {
      loseOnNextStateSubscribe = false;
      linked = false;
      emitConnectionState(ConnectionState.disconnected);
      throw const DeviceNotConnectedException.unknown();
    }
    await super.subscribe(serviceUUID, characteristicUUID, callback);
  }
}

class _TeardownFailsLink extends GatedBleLink {
  bool failEstimatorSubscribe = false;
  int teardownsAllowed = 1 << 30;

  void _failTeardownWhenSpent() {
    if (teardownsAllowed <= 0) {
      throw StateError('teardown failed while the queue is faulted');
    }
    teardownsAllowed--;
  }

  @override
  Future<void> disconnect() async {
    _failTeardownWhenSpent();
    await super.disconnect();
  }

  @override
  Future<void> disconnectConfirmed() async {
    _failTeardownWhenSpent();
    await super.disconnectConfirmed();
  }

  @override
  Future<void> subscribe(
    String serviceUUID,
    String characteristicUUID,
    void Function(Uint8List) callback,
  ) async {
    if (failEstimatorSubscribe &&
        characteristicUUID == Endpoint.estimator.uuid) {
      throw TimeoutException('native CCCD');
    }
    await super.subscribe(serviceUUID, characteristicUUID, callback);
  }
}

enum _Link { raw, admission }

DataTransport _over(_Link link, _DroppingTimeoutTransport t) => switch (link) {
  _Link.raw => t,
  _Link.admission => BleAdmissionTransport(
    transport: t,
    reserve: Object.new,
    release: (_) {},
  ),
};

int _teardowns(_Link link, _DroppingTimeoutTransport t) => switch (link) {
  _Link.raw => t.disconnectCalls,
  _Link.admission => t.confirmedDisconnectCalls,
};

void main() {
  for (final link in _Link.values) {
    _recoveryGroup(link);
  }
  for (final path in BleLinkPath.values) {
    _cancelGroup(path);
    _staleDiscoveryRow(path);
    _stalePresentDiscoveryRow(path);
    _linkLostDuringSubscribeRow(path);
    _estimatorFaultGroup(path);
    _failedRecoveryStateGroup(path);
    _failedTeardownStateGroup(path);
  }
}

void _estimatorFaultGroup(BleLinkPath path) {
  group('estimator faults across a BLE recovery (${path.name})', () {
    late _EstimatorSubscribeFailsLink link;
    late UnifiedDe1Transport de1;

    Future<void> timeoutWrite() {
      link.timeoutsLeft = 1;
      return de1.write(Endpoint.requestedState, Uint8List.fromList([0x02]));
    }

    Future<int> latestEstimatorLength() async =>
        (await de1.estimator.first).lengthInBytes;

    setUp(() async {
      link = _EstimatorSubscribeFailsLink()
        ..presentCharacteristics = [Endpoint.estimator.uuid];
      de1 = UnifiedDe1Transport(transport: overBleLink(path, link));
      await de1.connect();
      expect(await de1.subscribeEstimator(), isTrue);
    });

    tearDown(() async {
      if (!link.disposed) await link.dispose();
    });

    test('an A014-only subscribe failure finishes the recovery and marks '
        'the estimator unavailable', () async {
      final available = <bool>[];
      final sub = de1.estimatorAvailable.listen(available.add);
      addTearDown(sub.cancel);
      link.estimatorSubscribeError = StateError('A014 subscribe failed');

      await timeoutWrite();
      await settle();

      expect(link.linked, isTrue);
      expect(requestedStateWrites(link), 1);
      expect(available.last, isFalse);
      final water = de1.waterLevels.first;
      link.emitNotification(Endpoint.waterLevels, List<int>.filled(4, 7));
      expect((await water.timeout(const Duration(seconds: 1))).getUint8(0), 7);
      expect(await latestEstimatorLength(), 0);
    });

    test('an A014 subscribe timeout still fails the recovery', () async {
      final available = <bool>[];
      final sub = de1.estimatorAvailable.listen(available.add);
      addTearDown(sub.cancel);
      link.estimatorSubscribeError = BleTimeoutException('A014 CCCD');

      await expectLater(timeoutWrite(), throwsA(anything));
      await settle();

      expect(link.linked, isFalse);
      expect(requestedStateWrites(link), 0);
      expect(available.last, isFalse);
    });

    for (final (name, error) in <(String, Object Function())>[
      ('a lost device', () => const DeviceNotConnectedException.unknown()),
      ('a native CCCD timeout', () => TimeoutException('native CCCD')),
      ('an unmapped transport error', () => Exception('operationTimeout')),
    ]) {
      test('$name on the A014 subscribe still fails the recovery', () async {
        final available = <bool>[];
        final sub = de1.estimatorAvailable.listen(available.add);
        addTearDown(sub.cancel);
        link.estimatorSubscribeError = error();

        await expectLater(timeoutWrite(), throwsA(anything));
        await settle();

        expect(link.linked, isFalse);
        expect(requestedStateWrites(link), 0);
        expect(available.last, isFalse);
      });
    }

    test('a missing A014 attribute on the subscribe finishes the recovery '
        'and marks the estimator unavailable', () async {
      final available = <bool>[];
      final sub = de1.estimatorAvailable.listen(available.add);
      addTearDown(sub.cancel);
      link.estimatorSubscribeError = GattAttributeUnavailableException(
        operation: 'subscribe',
        path: 'A014',
      );

      await timeoutWrite();
      await settle();

      expect(link.linked, isTrue);
      expect(requestedStateWrites(link), 1);
      expect(available.last, isFalse);
    });

    test('a failed A014 CCCD write in a recovery passes no frame from the '
        'listener it keeps', () async {
      final frames = <ByteData>[];
      final sub = de1.estimator
          .where((d) => d.lengthInBytes >= bengleEstSampleBytes)
          .listen(frames.add);
      addTearDown(sub.cancel);
      link
        ..keepListenerOnError = true
        ..estimatorSubscribeError = GattAttributeUnavailableException(
          operation: 'subscribe',
          path: 'A014',
        );

      await timeoutWrite();
      await settle();
      expect(link.linked, isTrue);
      expect(link.subscribers.containsKey(Endpoint.estimator.uuid), isTrue);
      link.emitNotification(Endpoint.estimator, _sample(5));
      await settle();

      expect(frames, isEmpty);
      expect(await latestEstimatorLength(), 0);
    });

    test('a failed first A014 subscribe passes no frame from the listener '
        'it keeps', () async {
      final firstLink = _EstimatorSubscribeFailsLink()
        ..presentCharacteristics = [Endpoint.estimator.uuid]
        ..keepListenerOnError = true
        ..estimatorSubscribeError = StateError('A014 subscribe failed');
      addTearDown(firstLink.dispose);
      final first = UnifiedDe1Transport(
        transport: overBleLink(path, firstLink),
      );
      await first.connect();
      await expectLater(first.subscribeEstimator(), throwsA(isA<StateError>()));
      final frames = <ByteData>[];
      final sub = first.estimator
          .where((d) => d.lengthInBytes >= bengleEstSampleBytes)
          .listen(frames.add);
      addTearDown(sub.cancel);

      firstLink.emitNotification(Endpoint.estimator, _sample(6));
      await settle();

      expect(frames, isEmpty);
    });

    test('an A014 frame of the old link after a recovery is dropped', () async {
      final staleEstimator = link.subscribers[Endpoint.estimator.uuid]!;

      await timeoutWrite();
      await settle();
      staleEstimator(Uint8List.fromList(_sample(9)));
      await settle();

      expect(await latestEstimatorLength(), 0);
      link.emitNotification(Endpoint.estimator, _sample(2));
      await settle();
      final latest = await de1.estimator.first;
      expect(latest.lengthInBytes, bengleEstSampleBytes);
      expect(latest.getUint8(0), 2);
    });

    test('a recovery clears the estimator sample when it starts', () async {
      link.emitNotification(Endpoint.estimator, _sample(1));
      await settle();
      expect(await latestEstimatorLength(), bengleEstSampleBytes);
      final gate = link.connectGate = Completer<void>();

      final write = timeoutWrite();
      await settle();
      final duringRecovery = await latestEstimatorLength();
      gate.complete();
      await write;
      await settle();

      expect(duringRecovery, 0);
      expect(link.linked, isTrue);
    });
  });
}

void _staleDiscoveryRow(BleLinkPath path) {
  test('a stale estimator restore keeps the app\'s new request '
      '(${path.name})', () async {
    final link = _GatedDiscoveryLink()
      ..presentCharacteristics = [Endpoint.estimator.uuid];
    addTearDown(link.dispose);
    final de1 = UnifiedDe1Transport(transport: overBleLink(path, link));
    int estimatorSubscribes() =>
        link.subscribeCounts[Endpoint.estimator.uuid] ?? 0;
    Future<void> timeoutWrite() {
      link.timeoutsLeft = 1;
      return de1
          .write(Endpoint.requestedState, Uint8List.fromList([0x02]))
          .then<void>((_) {}, onError: (Object _) {});
    }

    await de1.connect();
    expect(await de1.subscribeEstimator(), isTrue);
    final stale = link.staleDiscoveryGate = Completer<void>();
    final first = timeoutWrite();
    await settle();

    await de1.disconnect();
    await de1.connect();
    expect(await de1.subscribeEstimator(), isTrue);
    stale.complete();
    await first;
    await settle();
    final before = estimatorSubscribes();

    await timeoutWrite();
    await settle();

    expect(estimatorSubscribes(), before + 1);
    expect(link.subscribers.containsKey(Endpoint.estimator.uuid), isTrue);
  });
}

void _stalePresentDiscoveryRow(BleLinkPath path) {
  test('a stale estimator restore that finds A014 after a cancel writes no '
      'CCCD and keeps the new link\'s listener (${path.name})', () async {
    final link = _GatedDiscoveryLink()
      ..presentCharacteristics = [Endpoint.estimator.uuid]
      ..staleDiscoveryResult = [Endpoint.estimator.uuid];
    addTearDown(link.dispose);
    final de1 = UnifiedDe1Transport(transport: overBleLink(path, link));
    await de1.connect();
    expect(await de1.subscribeEstimator(), isTrue);
    final stale = link.staleDiscoveryGate = Completer<void>();
    link.timeoutsLeft = 1;
    final first = de1
        .write(Endpoint.requestedState, Uint8List.fromList([0x02]))
        .then<void>((_) {}, onError: (Object _) {});
    await settle();

    await de1.disconnect();
    await de1.connect();
    expect(await de1.subscribeEstimator(), isTrue);
    final subscribes = link.subscribeCounts[Endpoint.estimator.uuid];
    final listener = link.subscribers[Endpoint.estimator.uuid];
    stale.complete();
    await first;
    await settle();

    expect(link.subscribeCounts[Endpoint.estimator.uuid], subscribes);
    expect(
      identical(link.subscribers[Endpoint.estimator.uuid], listener),
      isTrue,
    );
    link.emitNotification(Endpoint.estimator, _sample(3));
    await settle();
    expect((await de1.estimator.first).getUint8(0), 3);
  });
}

void _linkLostDuringSubscribeRow(BleLinkPath path) {
  test('a link lost while the A014 CCCD write is pending leaves the '
      'estimator unavailable (${path.name})', () async {
    final link = GatedBleLink()
      ..presentCharacteristics = [Endpoint.estimator.uuid];
    addTearDown(link.dispose);
    final de1 = UnifiedDe1Transport(transport: overBleLink(path, link));
    await de1.connect();
    final gate = link.subscribeGates[Endpoint.estimator.uuid] =
        Completer<void>();
    final subscribed = de1.subscribeEstimator();
    await settle();

    link.emitConnectionState(ConnectionState.disconnected);
    await settle();
    gate.complete();
    await subscribed;
    await settle();

    expect(await de1.estimatorAvailable.first, isFalse);
  });
}

void _failedRecoveryStateGroup(BleLinkPath path) {
  group('link state after a failed BLE recovery (${path.name})', () {
    late _LostDeviceLink link;
    late UnifiedDe1Transport de1;

    setUp(() async {
      link = _LostDeviceLink();
      de1 = UnifiedDe1Transport(transport: overBleLink(path, link));
      await de1.connect();
    });

    tearDown(() async {
      if (!link.disposed) await link.dispose();
    });

    test('a device lost during the recovery reports disconnected and resets '
        'the cached state', () async {
      final states = <ConnectionState>[];
      final sub = de1.connectionState.listen(states.add);
      addTearDown(sub.cancel);
      var cacheReset = false;
      final water = de1.waterLevels.listen(
        (_) {},
        onDone: () => cacheReset = true,
      );
      addTearDown(water.cancel);
      link
        ..loseOnNextStateSubscribe = true
        ..timeoutsLeft = 1;

      await expectLater(
        de1.write(Endpoint.requestedState, Uint8List.fromList([0x02])),
        throwsA(anything),
      );
      await settle();

      expect(link.linked, isFalse);
      expect(states.last, ConnectionState.disconnected);
      expect(
        states.where((s) => s == ConnectionState.disconnected),
        hasLength(1),
      );
      expect(cacheReset, isTrue);
    });

    test('a later connect after the failed recovery works', () async {
      link
        ..loseOnNextStateSubscribe = true
        ..timeoutsLeft = 1;
      await expectLater(
        de1.write(Endpoint.requestedState, Uint8List.fromList([0x00])),
        throwsA(anything),
      );
      await settle();
      expect(requestedStates(link), isEmpty);

      await de1.connect();
      expect(requestedStates(link), [0x02]);
      await de1.write(Endpoint.requestedState, Uint8List.fromList([0x02]));

      expect(link.linked, isTrue);
      expect(await de1.connectionState.first, ConnectionState.connected);
      expect(requestedStates(link), [0x02, 0x02]);
    });
  });
}

void _failedTeardownStateGroup(BleLinkPath path) {
  group('link state after a failed recovery teardown (${path.name})', () {
    late _TeardownFailsLink link;
    late UnifiedDe1Transport de1;
    late List<ConnectionState> states;
    late bool cacheReset;

    setUp(() async {
      link = _TeardownFailsLink()
        ..presentCharacteristics = [Endpoint.estimator.uuid];
      de1 = UnifiedDe1Transport(transport: overBleLink(path, link));
      await de1.connect();
      expect(await de1.subscribeEstimator(), isTrue);
      states = <ConnectionState>[];
      final sub = de1.connectionState.listen(states.add);
      addTearDown(sub.cancel);
      cacheReset = false;
      final water = de1.waterLevels.listen(
        (_) {},
        onDone: () => cacheReset = true,
      );
      addTearDown(water.cancel);
      await settle();
    });

    tearDown(() async {
      if (!link.disposed) await link.dispose();
    });

    test('a failed recovery whose teardown fails reports disconnected and '
        'resets the cached state', () async {
      link
        ..failEstimatorSubscribe = true
        ..teardownsAllowed = 1
        ..timeoutsLeft = 1;

      await expectLater(
        de1.write(Endpoint.requestedState, Uint8List.fromList([0x02])),
        throwsA(anything),
      );
      await settle();

      expect(states.last, ConnectionState.disconnected);
      expect(cacheReset, isTrue);
    });

    test(
      'a failed recovery with a good teardown reports one disconnected',
      () async {
        link
          ..failEstimatorSubscribe = true
          ..timeoutsLeft = 1;

        await expectLater(
          de1.write(Endpoint.requestedState, Uint8List.fromList([0x02])),
          throwsA(anything),
        );
        await settle();

        expect(link.linked, isFalse);
        expect(states.last, ConnectionState.disconnected);
        expect(
          states.where((s) => s == ConnectionState.disconnected),
          hasLength(1),
        );
        expect(cacheReset, isTrue);
      },
    );

    test('a recovery that fails after an app connect sends no disconnected '
        'after the new connect', () async {
      final gate = link.connectGate = Completer<void>();
      link.failEstimatorSubscribe = true;
      final write = de1
          .write(Endpoint.requestedState, Uint8List.fromList([0x02]))
          .then<void>((_) {}, onError: (Object _) {});
      await settle();
      final reconnect = de1.connect();
      await settle();
      gate.complete();
      await reconnect;
      await write;
      await settle();

      expect(link.linked, isTrue);
      final lastConnect = states.lastIndexOf(ConnectionState.connected);
      expect(lastConnect, greaterThanOrEqualTo(0));
      expect(
        states.sublist(lastConnect + 1),
        isNot(contains(ConnectionState.disconnected)),
      );
      expect(cacheReset, isFalse);
      expect(await de1.connectionState.first, ConnectionState.connected);
    });

    test('a recovery cancelled by an app disconnect and connect sends no '
        'disconnected after the new connect', () async {
      final gate = link.connectGate = Completer<void>();
      link.failEstimatorSubscribe = true;
      final write = de1
          .write(Endpoint.requestedState, Uint8List.fromList([0x02]))
          .then<void>((_) {}, onError: (Object _) {});
      await settle();
      final disconnect = de1.disconnect();
      await settle();
      link.failEstimatorSubscribe = false;
      final reconnect = disconnect.then((_) => de1.connect());
      await settle();
      gate.complete();
      await reconnect;
      await write;
      await settle();

      expect(link.linked, isTrue);
      final lastConnect = states.lastIndexOf(ConnectionState.connected);
      expect(lastConnect, greaterThanOrEqualTo(0));
      expect(
        states.sublist(lastConnect + 1),
        isNot(contains(ConnectionState.disconnected)),
      );
      expect(await de1.connectionState.first, ConnectionState.connected);
    });
  });
}

void _cancelGroup(BleLinkPath path) {
  group('estimator after a cancelled BLE recovery (${path.name})', () {
    late GatedBleLink link;
    late UnifiedDe1Transport de1;
    Object? writeError;

    Future<void> timeoutWrite({int state = 0x02}) => de1
        .write(Endpoint.requestedState, Uint8List.fromList([state]))
        .then<void>((_) {}, onError: (Object e) => writeError = e);

    int estimatorSubscribes() =>
        link.subscribeCounts[Endpoint.estimator.uuid] ?? 0;

    void expectNoEstimator() {
      expect(writeError, isA<BleTimeoutException>());
      expect(link.linked, isFalse);
      expect(link.subscribers.containsKey(Endpoint.estimator.uuid), isFalse);
      expect(estimatorSubscribes(), 1);
      expect(requestedStateWrites(link), 0);
    }

    setUp(() async {
      writeError = null;
      link = GatedBleLink()..presentCharacteristics = [Endpoint.estimator.uuid];
      de1 = UnifiedDe1Transport(transport: overBleLink(path, link));
      await de1.connect();
      expect(await de1.subscribeEstimator(), isTrue);
    });

    tearDown(() async {
      if (!link.disposed) await link.dispose();
    });

    test('app disconnect while the recovery disconnect is pending', () async {
      final gate = link.teardownGate = Completer<void>();
      final write = timeoutWrite();
      await settle();
      final disconnect = de1.disconnect();
      await settle();
      gate.complete();
      await disconnect;
      await write;
      await settle();

      expectNoEstimator();
    });

    test('app disconnect while the recovery connect is pending', () async {
      final gate = link.connectGate = Completer<void>();
      final write = timeoutWrite();
      await settle();
      final disconnect = de1.disconnect();
      await settle();
      gate.complete();
      await disconnect;
      await write;
      await settle();

      expectNoEstimator();
    });

    test('dispose while the recovery connect is pending', () async {
      final gate = link.connectGate = Completer<void>();
      final write = timeoutWrite();
      await settle();
      final dispose = de1.dispose();
      await settle();
      gate.complete();
      await dispose;
      await write;
      await settle();

      expectNoEstimator();
    });

    test('a cancelled estimator restore does not taint the new link', () async {
      final restore = link.subscribeGates[Endpoint.estimator.uuid] =
          Completer<void>();
      final write = timeoutWrite(state: 0x00);
      await settle();
      expect(estimatorSubscribes(), 2);

      await de1.disconnect();
      expect(requestedStates(link), isEmpty);
      await de1.connect();
      expect(requestedStates(link), [0x02]);
      restore.complete();
      await write;
      await settle();
      expect(writeError, isA<BleTimeoutException>());

      link.timeoutsLeft = 1;
      await timeoutWrite();
      await settle();

      expect(estimatorSubscribes(), 2);
      expect(link.subscribers.containsKey(Endpoint.estimator.uuid), isFalse);
      expect(requestedStates(link), [0x02, 0x02]);
      expect(link.linked, isTrue);
    });

    test('a later recovery does not restore the cancelled estimator', () async {
      final gate = link.connectGate = Completer<void>();
      final write = timeoutWrite(state: 0x00);
      await settle();
      final disconnect = de1.disconnect();
      await settle();
      gate.complete();
      await disconnect;
      await write;
      await settle();
      expect(requestedStates(link), isEmpty);

      await de1.connect();
      expect(requestedStates(link), [0x02]);
      link.timeoutsLeft = 1;
      await timeoutWrite();
      await settle();

      expect(estimatorSubscribes(), 1);
      expect(link.subscribers.containsKey(Endpoint.estimator.uuid), isFalse);
      expect(requestedStates(link), [0x02, 0x02]);
    });
  });
}

void _recoveryGroup(_Link link) {
  group('estimator after BLE timeout recovery (${link.name})', () {
    late _DroppingTimeoutTransport transport;
    late UnifiedDe1Transport de1;
    late List<ByteData> samples;
    late StreamSubscription<ByteData> sub;

    setUp(() async {
      transport = _DroppingTimeoutTransport()
        ..presentCharacteristics = [Endpoint.estimator.uuid];
      de1 = UnifiedDe1Transport(transport: _over(link, transport));
      samples = [];
      sub = de1.estimator
          .where((d) => d.lengthInBytes >= bengleEstSampleBytes)
          .listen(samples.add);
      await de1.connect();
    });

    tearDown(() async {
      await sub.cancel();
      await transport.dispose();
    });

    test('streams again when the machine still offers A014', () async {
      expect(await de1.subscribeEstimator(), isTrue);
      transport.emitNotification(Endpoint.estimator, _sample(1));
      await Future<void>.delayed(Duration.zero);
      expect(samples, hasLength(1));

      await _timeoutWrite(de1);
      expect(_teardowns(link, transport), 1);

      transport.emitNotification(Endpoint.estimator, _sample(2));
      await Future<void>.delayed(Duration.zero);

      expect(samples, hasLength(2));
      expect(samples.last.getUint8(0), 2);
      expect(transport.estimatorSubscribes, 2);
      expect(_requestedStateWrites(transport), 1);
    });

    test(
      'skips A014 when it is gone after recovery and retries the write',
      () async {
        expect(await de1.subscribeEstimator(), isTrue);
        transport.presentCharacteristics = const [];

        await _timeoutWrite(de1);

        expect(_teardowns(link, transport), 1);
        expect(transport.estimatorSubscribes, 1);
        expect(
          transport.subscribers.containsKey(Endpoint.estimator.uuid),
          isFalse,
        );
        expect(_requestedStateWrites(transport), 1);
      },
    );

    test(
      'clears the last estimator sample when A014 is gone after recovery',
      () async {
        expect(await de1.subscribeEstimator(), isTrue);
        transport.emitNotification(Endpoint.estimator, _sample(1));
        await Future<void>.delayed(Duration.zero);
        expect(samples, hasLength(1));
        transport.presentCharacteristics = const [];

        await _timeoutWrite(de1);

        final latest = await de1.estimator.first;
        expect(latest.lengthInBytes, 0);
        expect(samples, hasLength(1));
        expect(await de1.subscribeEstimator(), isFalse);
      },
    );

    test('a full disconnect clears the estimator request', () async {
      expect(await de1.subscribeEstimator(), isTrue);
      await de1.disconnect();
      await de1.connect();

      await _timeoutWrite(de1);

      expect(_teardowns(link, transport), 2);
      expect(transport.estimatorSubscribes, 1);
      expect(
        transport.subscribers.containsKey(Endpoint.estimator.uuid),
        isFalse,
      );
      expect(_requestedStateWrites(transport), 1);
    });

    test(
      'does not subscribe A014 when the estimator was never requested',
      () async {
        await _timeoutWrite(de1);

        expect(_teardowns(link, transport), 1);
        expect(transport.estimatorSubscribes, 0);
        expect(
          transport.subscribers.containsKey(Endpoint.estimator.uuid),
          isFalse,
        );
        expect(_requestedStateWrites(transport), 1);
      },
    );
  });
}
