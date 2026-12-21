import 'dart:async';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/device.dart' show ConnectionState;
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/services/ble/universal_ble_transport.dart';
import 'package:universal_ble/universal_ble.dart';

import 'fake_ble_transport.dart';
import 'fake_time.dart';

const queueFaultWriteTimeout = Duration(milliseconds: 100);
const queueFaultRecoveryGrace = Duration(milliseconds: 300);
const _fakeTimeStep = Duration(milliseconds: 1);
const _fakeTimeLimit = Duration(seconds: 3);
const _realTimeLimit = Duration(seconds: 3);

extension QueueFaultFakeTime on FakeTime {
  Stopwatch stopwatch() => run(() => clock.stopwatch()..start());

  Future<bool> _advanceUntil(bool Function() done, Duration within) async {
    final since = stopwatch();
    while (!done()) {
      if (since.elapsed >= within) return false;
      await elapse(_fakeTimeStep);
    }
    return true;
  }

  Future<void> until(
    bool Function() done, {
    Duration within = _fakeTimeLimit,
  }) async {
    if (!await _advanceUntil(done, within)) {
      fail('condition not reached in ${within.inMilliseconds} ms of fake time');
    }
  }

  Future<void> pumpUntil(bool Function() done) async {
    final since = Stopwatch()..start();
    while (!done()) {
      if (since.elapsed >= _realTimeLimit) {
        fail('condition not reached in ${_realTimeLimit.inMilliseconds} ms');
      }
      await elapse(Duration.zero);
    }
  }

  Future<T> drive<T>(
    FutureOr<T> Function() body, {
    Duration within = _fakeTimeLimit,
  }) async {
    final result = run(() => Future<T>.sync(body))
        .then<(T?, Object?, StackTrace?)>(
          (value) => (value, null, null),
          onError: (Object error, StackTrace trace) => (null, error, trace),
        );
    (T?, Object?, StackTrace?)? settled;
    unawaited(result.then((value) => settled = value));
    await until(() => settled != null, within: within);
    final (value, error, trace) = settled!;
    if (error != null) Error.throwWithStackTrace(error, trace!);
    return value as T;
  }

  Future<(Object?, Duration)> settled(
    Future<Object?> request, {
    required Duration within,
  }) async {
    final since = stopwatch();
    Object? outcome = 'still pending';
    var done = false;
    unawaited(
      request.then(
        (value) {
          outcome = value;
          done = true;
        },
        onError: (Object error) {
          outcome = error;
          done = true;
        },
      ),
    );
    await _advanceUntil(() => done, within);
    return (outcome, since.elapsed);
  }
}

final class QueueFaultWire {
  final String characteristic;
  final List<int> data;

  const QueueFaultWire(this.characteristic, this.data);
}

final class QueueFaultBlePlatform extends UniversalBlePlatform {
  final List<QueueFaultWire> wire = [];
  final Map<int, Completer<void>> holds = {};
  final Map<int, UniversalBleException> failures = {};
  BleConnectionState connectionStateResult = BleConnectionState.connected;
  Completer<void>? mmrHold;
  Completer<void>? connectionStateStall;

  static final String requestedState = BleUuidParser.string(
    Endpoint.requestedState.uuid,
  );
  static final String writeToMmr = BleUuidParser.string(
    Endpoint.writeToMMR.uuid,
  );

  Completer<void> holdState(int state) => holds[state] = Completer<void>();

  void failState(int state, UniversalBleErrorCode code) => failures[state] =
      UniversalBleException(code: code, message: 'simulated $code');

  List<int> get requestedStates => [
    for (final w in wire)
      if (w.characteristic == requestedState) w.data.first,
  ];

  int get mmrWrites => wire.where((w) => w.characteristic == writeToMmr).length;

  @override
  Future<void> writeValue(
    String deviceId,
    String service,
    String characteristic,
    Uint8List value,
    BleOutputProperty bleOutputProperty,
  ) async {
    wire.add(QueueFaultWire(characteristic, List<int>.of(value)));
    if (characteristic == writeToMmr) {
      final hold = mmrHold;
      mmrHold = null;
      if (hold != null) await hold.future;
      return;
    }
    if (characteristic != requestedState || value.isEmpty) return;
    final hold = holds.remove(value.first);
    final failure = failures.remove(value.first);
    if (hold != null) await hold.future;
    if (failure != null) throw failure;
  }

  @override
  Future<void> connect(
    String deviceId, {
    Duration? connectionTimeout,
    bool autoConnect = false,
    ConnectionPlatformConfig? platformConfig,
  }) async {
    connectionStateResult = BleConnectionState.connected;
    updateConnection(deviceId, true);
  }

  @override
  Future<void> disconnect(String deviceId) async {
    connectionStateResult = BleConnectionState.disconnected;
    updateConnection(deviceId, false);
  }

  @override
  Future<BleConnectionState> getConnectionState(String deviceId) async {
    final stall = connectionStateStall;
    if (stall != null) await stall.future;
    return connectionStateResult;
  }

  @override
  Future<AvailabilityState> getBluetoothAvailabilityState() async =>
      AvailabilityState.poweredOn;

  @override
  Future<bool> enableBluetooth() async => true;

  @override
  Future<bool> disableBluetooth() async => false;

  @override
  Future<void> startScan({
    ScanFilter? scanFilter,
    PlatformConfig? platformConfig,
  }) async {}

  @override
  Future<void> stopScan() async {}

  @override
  Future<bool> isScanning() async => false;

  @override
  Future<List<BleService>> discoverServices(
    String deviceId,
    bool withDescriptors,
  ) async => [];

  @override
  Future<void> setNotifiable(
    String deviceId,
    String service,
    String characteristic,
    BleInputProperty bleInputProperty,
  ) async {}

  @override
  Future<Uint8List> readValue(
    String deviceId,
    String service,
    String characteristic, {
    Duration? timeout,
  }) async => Uint8List(0);

  @override
  Future<int> requestMtu(String deviceId, int expectedMtu) async => 23;

  @override
  Future<int> readRssi(String deviceId) async => -50;

  @override
  Future<void> requestConnectionPriority(
    String deviceId,
    BleConnectionPriority priority,
  ) async {}

  @override
  Future<bool> isPaired(String deviceId) async => false;

  @override
  Future<bool> pair(String deviceId) async => true;

  @override
  Future<void> unpair(String deviceId) async {}

  @override
  Future<void> clearGattCache(String deviceId) async {}

  @override
  Future<List<BleDevice>> getSystemDevices(List<String>? withServices) async =>
      [];
}

final class QueueRoutedBleTransport extends FakeBleTransport {
  QueueRoutedBleTransport(this.ble);

  final UniversalBleTransport ble;
  bool routeWrites = false;
  bool linkRecoveryThroughBle = false;
  Object? connectFailure;
  static final Set<String> _routed = {
    Endpoint.requestedState.uuid,
    Endpoint.writeToMMR.uuid,
  };
  Completer<void>? disconnectHold;
  final Completer<void> linkRecoveryStarted = Completer<void>();

  static Future<(QueueFaultBlePlatform, QueueRoutedBleTransport)> start({
    required Stopwatch Function() newStopwatch,
    Duration faultRecoveryDisconnectTimeout = const Duration(milliseconds: 20),
  }) async {
    final platform = QueueFaultBlePlatform();
    UniversalBle.setInstance(platform);
    UniversalBle.clearQueue();
    UniversalBle.queueType = QueueType.perDevice;
    UniversalBle.timeout = queueFaultWriteTimeout;
    final ble = UniversalBleTransport(
      device: BleDevice(deviceId: 'QF:00:00:00:00:01', name: 'DE1'),
      isAndroidOverride: false,
      isLinuxOverride: false,
      faultRecoveryGrace: queueFaultRecoveryGrace,
      faultRecoveryDisconnectTimeout: faultRecoveryDisconnectTimeout,
      newStopwatch: newStopwatch,
    );
    await ble.connect();
    return (platform, QueueRoutedBleTransport(ble));
  }

  Future<void> stop() async {
    final hold = disconnectHold;
    if (hold != null && !hold.isCompleted) hold.complete();
    await ble.dispose();
    UniversalBle.clearQueue();
    UniversalBle.queueType = QueueType.global;
    UniversalBle.timeout = const Duration(seconds: 10);
    await dispose();
  }

  @override
  Stream<ConnectionState> get connectionState =>
      routeWrites ? ble.connectionState : super.connectionState;

  @override
  Future<void> queueRecoverySettled() =>
      routeWrites ? ble.queueRecoverySettled() : super.queueRecoverySettled();

  @override
  Future<void> write(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    bool withResponse = true,
    Duration? timeout,
  }) {
    if (!routeWrites || !_routed.contains(characteristicUUID)) {
      return super.write(
        serviceUUID,
        characteristicUUID,
        data,
        withResponse: withResponse,
        timeout: timeout,
      );
    }
    return ble.write(
      serviceUUID,
      characteristicUUID,
      data,
      withResponse: withResponse,
      timeout: timeout,
    );
  }

  @override
  Future<void> disconnect() async {
    if (routeWrites && !linkRecoveryStarted.isCompleted) {
      linkRecoveryStarted.complete();
    }
    final hold = disconnectHold;
    if (hold != null) await hold.future;
    if (routeWrites && linkRecoveryThroughBle) await ble.disconnect();
    await super.disconnect();
  }

  @override
  Future<void> connect() async {
    final failure = connectFailure;
    if (failure != null) throw failure;
    if (routeWrites && linkRecoveryThroughBle) await ble.connect();
    await super.connect();
  }
}
