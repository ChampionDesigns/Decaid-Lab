import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1_transport.dart'
    show defaultStopRecoveryDeadline;
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:universal_ble/universal_ble.dart';

import '../../../../../../helpers/fake_time.dart';
import '../../../../../../helpers/queue_fault_ble.dart';

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

final int _espresso = _code(MachineState.espresso);
final int _idle = _code(MachineState.idle);

Future<Object?> _outcome(Future<void> request) =>
    request.then<Object?>((_) => null, onError: (Object e) => e);

class _StateWriteDe1 extends UnifiedDe1 {
  _StateWriteDe1({required super.transport, super.newStopwatch});

  Future<void> writeStateWithoutResponse(MachineState state) => writeEndpoint(
    Endpoint.requestedState,
    Uint8List.fromList([_code(state)]),
    withResponse: false,
  );
}

int _pendingInQueue(QueueRoutedBleTransport transport) =>
    UniversalBle.getQueueDiagnostics(transport.ble.id).pendingOperations;

void main() {
  late QueueFaultBlePlatform platform;
  late QueueRoutedBleTransport transport;
  late _StateWriteDe1 de1;
  late FakeTime time;

  Future<void> connect() async {
    (platform, transport) = await QueueRoutedBleTransport.start(
      newStopwatch: time.newStopwatch,
    );
    transport.queueOnConnectResponses();
    de1 = _StateWriteDe1(transport: transport, newStopwatch: time.newStopwatch);
    await de1.onConnect();
    transport.routeWrites = true;
  }

  Future<void> start() async {
    time = FakeTime();
    await time.drive(connect);
    addTearDown(() => time.drive(transport.stop));
  }

  Future<Object?> requestState(MachineState state) =>
      time.run(() => _outcome(de1.requestState(state)));

  Future<Object?> writeStateWithoutResponse(MachineState state) =>
      time.run(() => _outcome(de1.writeStateWithoutResponse(state)));

  Future<Object?> setFan(int threshold) =>
      time.run(() => _outcome(de1.setFanThreshhold(threshold)));

  Future<T> settle<T>(Future<T> future) => time.drive(() => future);

  Future<(Future<Object?>,)> heldEspresso() async {
    final espresso = requestState(MachineState.espresso);
    await time.until(() => platform.requestedStates.contains(_espresso));
    return (espresso,);
  }

  group('a GATT write that times out', () {
    for (final stop in [MachineState.idle, MachineState.sleeping]) {
      test('a ${stop.name} queued behind it goes out after the queue '
          'recovery and the espresso is not sent again', () async {
        await start();
        final held = platform.holdState(_espresso);
        final (espresso,) = await heldEspresso();
        final stopped = requestState(stop);

        expect(await settle(espresso), isA<TimeoutException>());
        held.complete();

        expect(await settle(stopped), isNull);
        expect(platform.requestedStates, [_espresso, _code(stop)]);
      });
    }

    test('a stop whose link is gone after the recovery fails with a '
        'not-connected error', () async {
      await start();
      platform.holdState(_espresso);
      final (espresso,) = await heldEspresso();
      final stopped = requestState(MachineState.idle);

      expect(await settle(espresso), isA<TimeoutException>());

      expect(await settle(stopped), isA<DeviceNotConnectedException>());
      expect(platform.requestedStates, [_espresso]);
    });

    test('an espresso requested during the fault is not sent and does not '
        'hold back the stop', () async {
      await start();
      final held = platform.holdState(_espresso);
      final (first,) = await heldEspresso();
      final stopped = requestState(MachineState.idle);
      expect(await settle(first), isA<TimeoutException>());

      final second = await settle(requestState(MachineState.espresso));
      expect(second, isA<Exception>());
      expect(second, isNot(isA<TimeoutException>()));
      held.complete();

      expect(await settle(stopped), isNull);
      expect(platform.requestedStates, [_espresso, _code(MachineState.idle)]);
    });

    test('an MMR write cancelled by the fault is not sent again', () async {
      await start();
      final held = platform.holdState(_espresso);
      final (espresso,) = await heldEspresso();
      final mmr = setFan(50);
      await time.until(() => _pendingInQueue(transport) == 1);

      expect(await settle(espresso), isA<TimeoutException>());
      final error = await settle(mmr);
      expect(error, isA<UniversalBleException>());
      expect(
        (error as UniversalBleException).code,
        UniversalBleErrorCode.operationCancelled,
      );
      held.complete();
      await time.elapse(const Duration(milliseconds: 200));

      expect(platform.mmrWrites, 0);
      expect(platform.requestedStates, [_espresso]);
    });

    for (final state in [MachineState.steam, MachineState.schedIdle]) {
      test('a ${state.name} write cancelled by the fault is not sent '
          'again', () async {
        await start();
        final held = platform.holdState(_espresso);
        final (espresso,) = await heldEspresso();
        final cancelled = requestState(state);
        await time.until(() => _pendingInQueue(transport) == 1);

        expect(await settle(espresso), isA<TimeoutException>());
        expect(await settle(cancelled), isA<UniversalBleException>());
        held.complete();
        await time.elapse(const Duration(milliseconds: 200));

        expect(platform.requestedStates, [_espresso]);
      });
    }
  });

  test('a stop cancelled by the fault fails in bounded time when the '
      'recovery disconnect stalls', () async {
    await start();
    platform.holdState(_espresso);
    final (espresso,) = await heldEspresso();
    expect(await settle(espresso), isA<TimeoutException>());
    final stall = platform.connectionStateStall = Completer<void>();
    addTearDown(() {
      if (!stall.isCompleted) stall.complete();
    });

    final (sleep, _) = await time.settled(
      requestState(MachineState.sleeping),
      within: defaultStopRecoveryDeadline + const Duration(seconds: 1),
    );

    expect(sleep, isA<UniversalBleException>());
    expect(platform.requestedStates, [_espresso]);
  });

  group('after a queue fault whose recovery disconnect fails', () {
    Future<(Completer<void>, Future<Object?>)> idleCancelledByTheFault() async {
      await start();
      final held = platform.holdState(_espresso);
      final (espresso,) = await heldEspresso();
      final idle = requestState(MachineState.idle);
      await time.until(() => _pendingInQueue(transport) == 1);
      expect(await settle(espresso), isA<TimeoutException>());
      final stall = platform.connectionStateStall = Completer<void>();
      addTearDown(() {
        if (!stall.isCompleted) stall.complete();
        if (!held.isCompleted) held.complete();
      });
      return (held, idle);
    }

    test('a cancelled idle keeps trying until the stop deadline and fails '
        'there', () async {
      final (_, idle) = await idleCancelledByTheFault();

      final (outcome, elapsed) = await time.settled(
        idle,
        within: defaultStopRecoveryDeadline + const Duration(seconds: 1),
      );

      expect(outcome, isA<UniversalBleException>());
      expect(elapsed, greaterThanOrEqualTo(const Duration(seconds: 9)));
      expect(platform.requestedStates, [_espresso]);
    });

    test('a cancelled idle goes out once when the queue recovers before '
        'the stop deadline', () async {
      final (held, idle) = await idleCancelledByTheFault();
      await time.elapse(const Duration(seconds: 6));
      expect(platform.requestedStates, [_espresso]);

      held.complete();

      expect(await settle(idle), isNull);
      await time.elapse(const Duration(milliseconds: 300));
      expect(platform.requestedStates, [_espresso, _idle]);
    });
  });

  group('a stop whose own write times out', () {
    test('is not sent again after a newer espresso that went out during '
        'the link recovery', () async {
      await start();
      final recovery = transport.disconnectHold = Completer<void>();
      platform.failState(_idle, UniversalBleErrorCode.gattError);
      final idle = requestState(MachineState.idle);
      await time.until(() => transport.linkRecoveryStarted.isCompleted);

      expect(await settle(requestState(MachineState.espresso)), isNull);
      recovery.complete();

      expect(await settle(idle), isA<De1WriteSupersededException>());
      await time.elapse(const Duration(milliseconds: 300));
      expect(platform.requestedStates, [_idle, _espresso]);
    });

    test('waits for a newer espresso in flight when the link recovery ends, '
        'then is not sent', () async {
      await start();
      final recovery = transport.disconnectHold = Completer<void>();
      platform.failState(_idle, UniversalBleErrorCode.gattError);
      final idle = requestState(MachineState.idle);
      await time.until(() => transport.linkRecoveryStarted.isCompleted);
      UniversalBle.timeout = const Duration(seconds: 3);
      final held = platform.holdState(_espresso);
      final espresso = requestState(MachineState.espresso);
      await time.until(() => platform.requestedStates.contains(_espresso));

      recovery.complete();
      await time.elapse(const Duration(milliseconds: 300));
      expect(platform.requestedStates, [_idle, _espresso]);
      held.complete();

      expect(await settle(espresso), isNull);
      expect(await settle(idle), isA<De1WriteSupersededException>());
      expect(platform.requestedStates, [_idle, _espresso]);
    });
  });

  group('an idle that starts on the wire behind a write that fails with a '
      'GATT error, and that the link teardown aborts', () {
    Future<(Future<Object?>, Future<Object?>)> idleAbortedByTeardown({
      Future<Object?> Function(MachineState)? write,
    }) async {
      transport.linkRecoveryThroughBle = true;
      final recovery = transport.disconnectHold = Completer<void>();
      final espressoHold = platform.holdState(_espresso);
      platform.failState(_espresso, UniversalBleErrorCode.gattError);
      final (first,) = await heldEspresso();
      final heldIdle = platform.holdState(_idle);
      platform.failState(_idle, UniversalBleErrorCode.deviceDisconnected);
      final idle = (write ?? requestState)(MachineState.idle);
      await time.until(() => _pendingInQueue(transport) == 1);

      espressoHold.complete();
      await time.until(() => transport.linkRecoveryStarted.isCompleted);
      expect(platform.requestedStates, [_espresso, _idle]);
      heldIdle.complete();
      await time.elapse(const Duration(milliseconds: 10));
      recovery.complete();
      return (first, idle);
    }

    test('goes out after the link recovery', () async {
      await start();
      final (first, idle) = await idleAbortedByTeardown();

      expect(await settle(idle), isNull);
      expect(await settle(first), isA<De1WriteSupersededException>());
      expect(platform.requestedStates, [_espresso, _idle, _idle]);
    });

    test('goes out after the link recovery when it is written without a '
        'response', () async {
      await start();
      final (first, idle) = await idleAbortedByTeardown(
        write: writeStateWithoutResponse,
      );

      expect(await settle(idle), isNull);
      expect(await settle(first), isA<De1WriteSupersededException>());
      expect(platform.requestedStates, [_espresso, _idle, _idle]);
    });

    test('fails with a not-connected error and is not sent again when the '
        'link recovery fails', () async {
      await start();
      transport.connectFailure = StateError('simulated reconnect failure');
      final (first, idle) = await idleAbortedByTeardown();

      expect(await settle(idle), isA<DeviceNotConnectedException>());
      await settle(first);
      await time.elapse(const Duration(milliseconds: 300));
      expect(platform.requestedStates, [_espresso, _idle]);
    });
  });

  group('a GATT error that clears the queue', () {
    Future<(Object?, Object?)> espressoThenFillerThenIdle() async {
      final held = platform.holdState(_espresso);
      platform.failState(_espresso, UniversalBleErrorCode.gattError);
      final (espresso,) = await heldEspresso();
      final mmr = setFan(50);
      final idle = requestState(MachineState.idle);
      await time.until(() => _pendingInQueue(transport) == 2);
      held.complete();
      final outcomes = (await settle(espresso), await settle(idle));
      await settle(mmr);
      return outcomes;
    }

    test('an idle cancelled behind the next write goes out after the link '
        'recovery and the espresso is refused', () async {
      await start();
      final (espresso, idle) = await espressoThenFillerThenIdle();

      expect(espresso, isA<De1WriteSupersededException>());
      expect(idle, isNull);
      expect(platform.requestedStates, [_espresso, _code(MachineState.idle)]);
      expect(platform.mmrWrites, 1);
    });

    test('an espresso requested after the idle and sent during the link '
        'recovery stands; the idle is not sent after it', () async {
      await start();
      final recovery = transport.disconnectHold = Completer<void>();
      final held = platform.holdState(_espresso);
      platform.failState(_espresso, UniversalBleErrorCode.gattError);
      final (first,) = await heldEspresso();
      final mmr = setFan(50);
      final idle = requestState(MachineState.idle);
      await time.until(() => _pendingInQueue(transport) == 2);
      held.complete();
      await time.until(() => transport.linkRecoveryStarted.isCompleted);

      expect(await settle(requestState(MachineState.espresso)), isNull);
      recovery.complete();

      expect(await settle(first), isA<De1WriteSupersededException>());
      expect(await settle(idle), isA<De1WriteSupersededException>());
      await settle(mmr);
      expect(platform.requestedStates, [_espresso, _espresso]);
    });

    test('an espresso requested after the idle that a second fault cancels '
        'before the wire does not stop the idle', () async {
      await start();
      final recovery = transport.disconnectHold = Completer<void>();
      final held = platform.holdState(_espresso);
      platform.failState(_espresso, UniversalBleErrorCode.gattError);
      final (first,) = await heldEspresso();
      final mmr = setFan(50);
      final idle = requestState(MachineState.idle);
      await time.until(() => _pendingInQueue(transport) == 2);
      held.complete();
      await time.until(() => transport.linkRecoveryStarted.isCompleted);

      platform.mmrHold = Completer<void>();
      final heldMmr = setFan(51);
      await time.until(() => platform.mmrWrites >= 1);
      final second = requestState(MachineState.espresso);
      await time.until(() => _pendingInQueue(transport) == 1);
      recovery.complete();

      expect(await settle(first), isA<De1WriteSupersededException>());
      expect(await settle(second), isA<UniversalBleException>());
      expect(await settle(idle), isNull);
      await settle(heldMmr);
      await settle(mmr);
      expect(platform.requestedStates, [_espresso, _code(MachineState.idle)]);
    });

    test('an idle that waits for a newer espresso is not sent after an '
        'explicit disconnect', () async {
      await start();
      final recovery = transport.disconnectHold = Completer<void>();
      final held = platform.holdState(_espresso);
      platform.failState(_espresso, UniversalBleErrorCode.gattError);
      final (first,) = await heldEspresso();
      final mmr = setFan(50);
      final idle = requestState(MachineState.idle);
      await time.until(() => _pendingInQueue(transport) == 2);
      held.complete();
      await time.until(() => transport.linkRecoveryStarted.isCompleted);

      UniversalBle.timeout = const Duration(seconds: 1);
      platform.mmrHold = Completer<void>();
      final heldMmr = setFan(51);
      await time.until(() => platform.mmrWrites >= 1);
      final second = requestState(MachineState.espresso);
      await time.until(() => _pendingInQueue(transport) == 1);
      recovery.complete();
      await time.elapse(const Duration(milliseconds: 100));
      await time.drive(de1.disconnect);

      expect(await settle(idle), isA<DeviceNotConnectedException>());
      await settle(first);
      await settle(second);
      await settle(heldMmr);
      await settle(mmr);
      expect(platform.requestedStates, [_espresso]);
    });
  });
}
