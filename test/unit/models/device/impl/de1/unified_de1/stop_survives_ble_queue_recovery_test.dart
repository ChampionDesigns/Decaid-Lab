import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:universal_ble/universal_ble.dart';

import '../../../../../../helpers/queue_fault_ble.dart';

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

final int _espresso = _code(MachineState.espresso);

Future<Object?> _outcome(Future<void> request) =>
    request.then<Object?>((_) => null, onError: (Object e) => e);

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not reached in 3 s');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

int _pendingInQueue(QueueRoutedBleTransport transport) =>
    UniversalBle.getQueueDiagnostics(transport.ble.id).pendingOperations;

void main() {
  late QueueFaultBlePlatform platform;
  late QueueRoutedBleTransport transport;
  late UnifiedDe1 de1;

  setUp(() async {
    (platform, transport) = await QueueRoutedBleTransport.start();
    addTearDown(transport.stop);
    transport.queueOnConnectResponses();
    de1 = UnifiedDe1(transport: transport);
    await de1.onConnect();
    transport.routeWrites = true;
  });

  Future<(Future<Object?>,)> heldEspresso() async {
    final espresso = _outcome(de1.requestState(MachineState.espresso));
    await _until(() => platform.requestedStates.contains(_espresso));
    return (espresso,);
  }

  group('a GATT write that times out', () {
    for (final stop in [MachineState.idle, MachineState.sleeping]) {
      test('a ${stop.name} queued behind it goes out after the queue '
          'recovery and the espresso is not sent again', () async {
        final held = platform.holdState(_espresso);
        final (espresso,) = await heldEspresso();
        final stopped = _outcome(de1.requestState(stop));

        expect(await espresso, isA<TimeoutException>());
        held.complete();

        expect(await stopped, isNull);
        expect(platform.requestedStates, [_espresso, _code(stop)]);
      });
    }

    test('a stop whose link is gone after the recovery fails with a '
        'not-connected error', () async {
      platform.holdState(_espresso);
      final (espresso,) = await heldEspresso();
      final stopped = _outcome(de1.requestState(MachineState.idle));

      expect(await espresso, isA<TimeoutException>());

      expect(await stopped, isA<DeviceNotConnectedException>());
      expect(platform.requestedStates, [_espresso]);
    });

    test('an espresso requested during the fault is not sent and does not '
        'hold back the stop', () async {
      final held = platform.holdState(_espresso);
      final (first,) = await heldEspresso();
      final stopped = _outcome(de1.requestState(MachineState.idle));
      expect(await first, isA<TimeoutException>());

      final second = await _outcome(de1.requestState(MachineState.espresso));
      expect(second, isA<Exception>());
      expect(second, isNot(isA<TimeoutException>()));
      held.complete();

      expect(await stopped, isNull);
      expect(platform.requestedStates, [_espresso, _code(MachineState.idle)]);
    });

    test('an MMR write cancelled by the fault is not sent again', () async {
      final held = platform.holdState(_espresso);
      final (espresso,) = await heldEspresso();
      final mmr = _outcome(de1.setFanThreshhold(50));
      await _until(() => _pendingInQueue(transport) == 1);

      expect(await espresso, isA<TimeoutException>());
      final error = await mmr;
      expect(error, isA<UniversalBleException>());
      expect(
        (error as UniversalBleException).code,
        UniversalBleErrorCode.operationCancelled,
      );
      held.complete();
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(platform.mmrWrites, 0);
      expect(platform.requestedStates, [_espresso]);
    });

    for (final state in [MachineState.steam, MachineState.schedIdle]) {
      test('a ${state.name} write cancelled by the fault is not sent '
          'again', () async {
        final held = platform.holdState(_espresso);
        final (espresso,) = await heldEspresso();
        final cancelled = _outcome(de1.requestState(state));
        await _until(() => _pendingInQueue(transport) == 1);

        expect(await espresso, isA<TimeoutException>());
        expect(await cancelled, isA<UniversalBleException>());
        held.complete();
        await Future<void>.delayed(const Duration(milliseconds: 200));

        expect(platform.requestedStates, [_espresso]);
      });
    }
  });

  test('a stop cancelled by the fault fails in bounded time when the '
      'recovery disconnect stalls', () async {
    platform.holdState(_espresso);
    final (espresso,) = await heldEspresso();
    expect(await espresso, isA<TimeoutException>());
    final stall = platform.connectionStateStall = Completer<void>();
    addTearDown(() {
      if (!stall.isCompleted) stall.complete();
    });

    final sleep = await _outcome(de1.requestState(MachineState.sleeping))
        .timeout(const Duration(seconds: 5), onTimeout: () => 'still pending');

    expect(sleep, isA<UniversalBleException>());
    expect(platform.requestedStates, [_espresso]);
  });

  group('a GATT error that clears the queue', () {
    Future<(Object?, Object?)> espressoThenFillerThenIdle() async {
      final held = platform.holdState(_espresso);
      platform.failState(_espresso, UniversalBleErrorCode.gattError);
      final (espresso,) = await heldEspresso();
      final mmr = _outcome(de1.setFanThreshhold(50));
      final idle = _outcome(de1.requestState(MachineState.idle));
      await _until(() => _pendingInQueue(transport) == 2);
      held.complete();
      final outcomes = (await espresso, await idle);
      await mmr;
      return outcomes;
    }

    test('an idle cancelled behind the next write goes out after the link '
        'recovery and the espresso is refused', () async {
      final (espresso, idle) = await espressoThenFillerThenIdle();

      expect(espresso, isA<De1WriteSupersededException>());
      expect(idle, isNull);
      expect(platform.requestedStates, [_espresso, _code(MachineState.idle)]);
      expect(platform.mmrWrites, 1);
    });

    test('an espresso requested after the idle and sent during the link '
        'recovery stands; the idle is not sent after it', () async {
      final recovery = transport.disconnectHold = Completer<void>();
      final held = platform.holdState(_espresso);
      platform.failState(_espresso, UniversalBleErrorCode.gattError);
      final (first,) = await heldEspresso();
      final mmr = _outcome(de1.setFanThreshhold(50));
      final idle = _outcome(de1.requestState(MachineState.idle));
      await _until(() => _pendingInQueue(transport) == 2);
      held.complete();
      await transport.linkRecoveryStarted.future;

      expect(await _outcome(de1.requestState(MachineState.espresso)), isNull);
      recovery.complete();

      expect(await first, isA<De1WriteSupersededException>());
      expect(await idle, isA<De1WriteSupersededException>());
      await mmr;
      expect(platform.requestedStates, [_espresso, _espresso]);
    });

    test('an espresso requested after the idle that a second fault cancels '
        'before the wire does not stop the idle', () async {
      final recovery = transport.disconnectHold = Completer<void>();
      final held = platform.holdState(_espresso);
      platform.failState(_espresso, UniversalBleErrorCode.gattError);
      final (first,) = await heldEspresso();
      final mmr = _outcome(de1.setFanThreshhold(50));
      final idle = _outcome(de1.requestState(MachineState.idle));
      await _until(() => _pendingInQueue(transport) == 2);
      held.complete();
      await transport.linkRecoveryStarted.future;

      platform.mmrHold = Completer<void>();
      final heldMmr = _outcome(de1.setFanThreshhold(51));
      await _until(() => platform.mmrWrites >= 1);
      final second = _outcome(de1.requestState(MachineState.espresso));
      await _until(() => _pendingInQueue(transport) == 1);
      recovery.complete();

      expect(await first, isA<De1WriteSupersededException>());
      expect(await second, isA<UniversalBleException>());
      expect(await idle, isNull);
      await heldMmr;
      await mmr;
      expect(platform.requestedStates, [_espresso, _code(MachineState.idle)]);
    });

    test('an idle that waits for a newer espresso is not sent after an '
        'explicit disconnect', () async {
      final recovery = transport.disconnectHold = Completer<void>();
      final held = platform.holdState(_espresso);
      platform.failState(_espresso, UniversalBleErrorCode.gattError);
      final (first,) = await heldEspresso();
      final mmr = _outcome(de1.setFanThreshhold(50));
      final idle = _outcome(de1.requestState(MachineState.idle));
      await _until(() => _pendingInQueue(transport) == 2);
      held.complete();
      await transport.linkRecoveryStarted.future;

      UniversalBle.timeout = const Duration(seconds: 1);
      platform.mmrHold = Completer<void>();
      final heldMmr = _outcome(de1.setFanThreshhold(51));
      await _until(() => platform.mmrWrites >= 1);
      final second = _outcome(de1.requestState(MachineState.espresso));
      await _until(() => _pendingInQueue(transport) == 1);
      recovery.complete();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await de1.disconnect();

      expect(await idle, isA<DeviceNotConnectedException>());
      await first;
      await second;
      await heldMmr;
      await mmr;
      expect(platform.requestedStates, [_espresso]);
    });
  });
}
