import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/device.dart';
import 'package:reaprime/src/models/device/device_implementation.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/pending_stops.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/transport/ble_timeout_exception.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:reaprime/src/services/device_factory.dart';
import 'package:reaprime/src/services/device_matcher.dart';

import '../../../../../../helpers/fake_ble_transport.dart';

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

final int _idle = _code(MachineState.idle);
final int _sleep = _code(MachineState.sleeping);
final int _espresso = _code(MachineState.espresso);

Future<Object?> _outcome(Future<void> request) =>
    request.then<Object?>((_) => null, onError: (Object e) => e);

final class _LossyBleTransport extends FakeBleTransport {
  bool timeOutNextMmrWrite = false;
  bool failNextStateWrite = false;
  Completer<void>? holdNextState;
  bool failHeldState = true;
  Completer<void>? disconnectHold;
  Completer<void> linkDown = Completer<void>();

  List<int> get requestedStates => [
    for (final w in writes)
      if (w.characteristicUUID == Endpoint.requestedState.uuid) w.data.first,
  ];

  void loseLink() => emitConnectionState(ConnectionState.disconnected);

  @override
  Future<void> write(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    bool withResponse = true,
    Duration? timeout,
  }) async {
    await super.write(
      serviceUUID,
      characteristicUUID,
      data,
      withResponse: withResponse,
      timeout: timeout,
    );
    final hold = holdNextState;
    if (characteristicUUID == Endpoint.requestedState.uuid && hold != null) {
      holdNextState = null;
      await hold.future;
      if (failHeldState) throw StateError('GATT write failed late');
    }
    if (characteristicUUID == Endpoint.requestedState.uuid &&
        failNextStateWrite) {
      failNextStateWrite = false;
      throw StateError('GATT write rejected');
    }
    if (characteristicUUID == Endpoint.writeToMMR.uuid && timeOutNextMmrWrite) {
      timeOutNextMmrWrite = false;
      throw BleTimeoutException('MMR write');
    }
  }

  @override
  Future<void> disconnect() async {
    await super.disconnect();
    loseLink();
    if (!linkDown.isCompleted) linkDown.complete();
    final hold = disconnectHold;
    if (hold != null) await hold.future;
  }

  @override
  Future<void> connect() async {
    await super.connect();
    emitConnectionState(ConnectionState.connected);
  }
}

void main() {
  Future<void> settle() => pumpEventQueue(times: 200);

  group('the in-app BLE link recovery', () {
    late _LossyBleTransport transport;
    late UnifiedDe1 de1;

    setUp(() async {
      transport = _LossyBleTransport();
      addTearDown(transport.dispose);
      transport.queueOnConnectResponses();
      de1 = UnifiedDe1(transport: transport, pendingStops: PendingStops());
      await de1.onConnect();
      transport.writes.clear();
    });

    Future<Completer<void>> loseLink() async {
      final hold = transport.disconnectHold = Completer<void>();
      transport.linkDown = Completer<void>();
      transport.timeOutNextMmrWrite = true;
      unawaited(_outcome(de1.setFanThreshhold(50)));
      await transport.linkDown.future;
      return hold;
    }

    Future<void> reconnect(Completer<void> hold) async {
      transport.disconnectHold = null;
      transport.queueOnConnectResponses();
      hold.complete();
      await settle();
    }

    test('sends one idle after the reconnect when a stop failed during the '
        'link loss', () async {
      final hold = await loseLink();
      expect(
        await _outcome(de1.requestState(MachineState.idle)),
        isA<DeviceNotConnectedException>(),
      );

      await reconnect(hold);

      expect(transport.requestedStates, [_idle]);
    });

    test('sends one idle after the reconnect when a sleep failed during the '
        'link loss', () async {
      final hold = await loseLink();
      expect(
        await _outcome(de1.requestState(MachineState.sleeping)),
        isA<DeviceNotConnectedException>(),
      );

      await reconnect(hold);

      expect(transport.requestedStates, [_idle]);
    });

    test('sends no state after the reconnect when no stop was '
        'requested', () async {
      final hold = await loseLink();

      await reconnect(hold);

      expect(transport.requestedStates, isEmpty);
    });

    test('sends no idle after the reconnect when the app requested a start '
        'after the failed stop', () async {
      final hold = await loseLink();
      await _outcome(de1.requestState(MachineState.idle));
      expect(
        await _outcome(de1.requestState(MachineState.espresso)),
        isA<DeviceNotConnectedException>(),
      );

      await reconnect(hold);

      expect(transport.requestedStates, isEmpty);
    });

    test('sends no state after the reconnect when the stop failed while the '
        'link was up', () async {
      transport.failNextStateWrite = true;
      expect(
        await _outcome(de1.requestState(MachineState.idle)),
        isA<StateError>(),
      );
      transport.writes.clear();

      final hold = await loseLink();
      await reconnect(hold);

      expect(transport.requestedStates, isEmpty);
    });

    test('sends one idle on the recovered link when a stop in flight at the '
        'reconnect fails after it', () async {
      final held = transport.holdNextState = Completer<void>();
      final sleep = _outcome(de1.requestState(MachineState.sleeping));
      await settle();
      final hold = await loseLink();
      await reconnect(hold);
      expect(transport.requestedStates, [_sleep]);

      held.complete();
      expect(await sleep, isA<StateError>());
      await settle();

      expect(transport.requestedStates, [_sleep, _idle]);
    });

    test('a confirmed idle clears the lost stop, so a second reconnect sends '
        'nothing', () async {
      final first = await loseLink();
      await _outcome(de1.requestState(MachineState.idle));
      await reconnect(first);
      expect(transport.requestedStates, [_idle]);

      final second = await loseLink();
      await reconnect(second);

      expect(transport.requestedStates, [_idle]);
    });
  });

  group('the machine reconnect', () {
    late PendingStops pendingStops;
    late _LossyBleTransport firstLink;

    Future<UnifiedDe1> connected(
      _LossyBleTransport transport, {
      FutureOr<UnifiedDe1> Function(_LossyBleTransport)? create,
    }) async {
      addTearDown(transport.dispose);
      transport.queueOnConnectResponses();
      final de1 =
          await create?.call(transport) ??
          UnifiedDe1(transport: transport, pendingStops: pendingStops);
      await de1.onConnect();
      return de1;
    }

    setUp(() => pendingStops = PendingStops());

    Future<UnifiedDe1> lostMachine() async {
      firstLink = _LossyBleTransport();
      final de1 = await connected(firstLink);
      firstLink.writes.clear();
      firstLink.loseLink();
      return de1;
    }

    test('sends one idle on the new connection when a stop failed during '
        'the link loss', () async {
      final lost = await lostMachine();
      expect(
        await _outcome(lost.requestState(MachineState.sleeping)),
        isA<DeviceNotConnectedException>(),
      );

      final link = _LossyBleTransport();
      await connected(link);
      await settle();

      expect(link.requestedStates, [_idle]);
      expect(firstLink.requestedStates, isEmpty);
    });

    test('sends no state on the new connection when no stop was '
        'requested', () async {
      await lostMachine();

      final link = _LossyBleTransport();
      await connected(link);
      await settle();

      expect(link.requestedStates, isEmpty);
    });

    test('sends no idle on the new connection when the app requested a start '
        'after the failed stop', () async {
      final lost = await lostMachine();
      await _outcome(lost.requestState(MachineState.idle));
      await _outcome(lost.requestState(MachineState.espresso));

      final link = _LossyBleTransport();
      await connected(link);
      await settle();

      expect(link.requestedStates, isEmpty);
    });

    test('a confirmed idle clears the lost stop, so the next reconnect sends '
        'nothing', () async {
      final lost = await lostMachine();
      await _outcome(lost.requestState(MachineState.idle));
      final secondLink = _LossyBleTransport();
      await connected(secondLink);
      await settle();
      expect(secondLink.requestedStates, [_idle]);
      secondLink.loseLink();

      final thirdLink = _LossyBleTransport();
      await connected(thirdLink);
      await settle();

      expect(thirdLink.requestedStates, isEmpty);
    });

    Future<(UnifiedDe1, Completer<void>, Future<Object?>)>
    oldStopHeldAcrossTheLoss({bool fails = true}) async {
      firstLink = _LossyBleTransport();
      final old = await connected(firstLink);
      firstLink.writes.clear();
      final held = firstLink.holdNextState = Completer<void>();
      firstLink.failHeldState = fails;
      final stop = _outcome(old.requestState(MachineState.sleeping));
      await settle();
      firstLink.loseLink();
      await settle();
      return (old, held, stop);
    }

    test('a late failure of the old machine stop sends one idle on the new '
        'connection', () async {
      final (_, held, stop) = await oldStopHeldAcrossTheLoss();
      final link = _LossyBleTransport();
      await connected(link);
      await settle();
      expect(link.requestedStates, isEmpty);

      held.complete();
      expect(await stop, isA<StateError>());
      await settle();

      expect(link.requestedStates, [_idle]);
      expect(firstLink.requestedStates, [_sleep]);
    });

    test('a late failure of the old machine stop after a newer start on the '
        'new machine sends no idle', () async {
      final (_, held, stop) = await oldStopHeldAcrossTheLoss();
      final link = _LossyBleTransport();
      final machine = await connected(link);
      await settle();
      expect(await _outcome(machine.requestState(MachineState.espresso)), null);

      held.complete();
      await stop;
      await settle();
      final thirdLink = _LossyBleTransport();
      await connected(thirdLink);
      await settle();

      expect(link.requestedStates, [_espresso]);
      expect(thirdLink.requestedStates, isEmpty);
    });

    test('a stop that fails while the new link stands clears the lost stop, so '
        'a late failure of the old machine stop sends no idle', () async {
      final (_, held, stop) = await oldStopHeldAcrossTheLoss();
      final link = _LossyBleTransport();
      final machine = await connected(link);
      await settle();
      link.failNextStateWrite = true;
      expect(
        await _outcome(machine.requestState(MachineState.idle)),
        isA<StateError>(),
      );

      held.complete();
      expect(await stop, isA<StateError>());
      await settle();
      final thirdLink = _LossyBleTransport();
      await connected(thirdLink);
      await settle();

      expect(link.requestedStates, [_idle]);
      expect(thirdLink.requestedStates, isEmpty);
    });

    test('a late success of the old machine stop does not clear a newer lost '
        'stop', () async {
      final (_, held, stop) = await oldStopHeldAcrossTheLoss(fails: false);
      final link = _LossyBleTransport();
      final machine = await connected(link);
      await settle();
      link.loseLink();
      expect(
        await _outcome(machine.requestState(MachineState.idle)),
        isA<DeviceNotConnectedException>(),
      );

      held.complete();
      expect(await stop, isNull);
      await settle();
      final thirdLink = _LossyBleTransport();
      await connected(thirdLink);
      await settle();

      expect(thirdLink.requestedStates, [_idle]);
    });

    test('machines that the BLE matcher and the BLE factory make share the '
        'lost stop', () async {
      firstLink = _LossyBleTransport();
      final lost = await connected(
        firstLink,
        create: (transport) async => await DeviceMatcher.match(
          transport: transport,
          advertisedName: 'DE1',
          pendingStops: pendingStops,
        ) as UnifiedDe1,
      );
      firstLink.loseLink();
      await _outcome(lost.requestState(MachineState.idle));

      final link = _LossyBleTransport();
      await connected(
        link,
        create: (transport) =>
            DeviceFactory.createBle(
                  DeviceImplementation.unifiedDe1,
                  transport,
                  pendingStops: pendingStops,
                )!
                as UnifiedDe1,
      );
      await settle();

      expect(link.requestedStates, [_idle]);
    });
  });
}
