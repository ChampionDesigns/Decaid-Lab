import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1_transport.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/transport/ble_operation_cancelled_exception.dart';
import 'package:reaprime/src/models/device/transport/ble_timeout_exception.dart';
import 'package:universal_ble/universal_ble.dart';

import '../../../../../../helpers/fake_time.dart';
import '../../../../../../helpers/queue_fault_ble.dart';

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

final int _espresso = _code(MachineState.espresso);
final int _idle = _code(MachineState.idle);

const _deadline = Duration(milliseconds: 800);
const _margin = Duration(milliseconds: 700);

Future<Object?> _outcome(Future<void> request) =>
    request.then<Object?>((_) => null, onError: (Object e) => e);

int _pendingInQueue(QueueRoutedBleTransport transport) =>
    UniversalBle.getQueueDiagnostics(transport.ble.id).pendingOperations;

void main() {
  late QueueFaultBlePlatform platform;
  late QueueRoutedBleTransport transport;
  late UnifiedDe1 de1;
  late FakeTime time;

  Future<void> connect(
    Duration faultRecoveryDisconnectTimeout, {
    Duration stopRecoveryDeadline = _deadline,
  }) async {
    (platform, transport) = await QueueRoutedBleTransport.start(
      newStopwatch: time.newStopwatch,
      faultRecoveryDisconnectTimeout: faultRecoveryDisconnectTimeout,
    );
    transport.queueOnConnectResponses();
    de1 = UnifiedDe1(
      transport: transport,
      stopRecoveryDeadline: stopRecoveryDeadline,
      newStopwatch: time.newStopwatch,
    );
    await de1.onConnect();
    transport.routeWrites = true;
  }

  Future<void> start() async {
    time = FakeTime();
    await time.drive(() => connect(const Duration(milliseconds: 20)));
    addTearDown(() => time.drive(transport.stop));
  }

  Future<Object?> requestState(MachineState state) =>
      time.run(() => _outcome(de1.requestState(state)));

  Future<Object?> setFan(int threshold) =>
      time.run(() => _outcome(de1.setFanThreshhold(threshold)));

  Future<(Object?, Duration)> settled(Future<Object?> request) =>
      time.settled(request, within: _deadline + _margin);

  Future<(Future<Object?>, Future<Object?>, Future<Object?>)>
  espressoThenFillerThenIdle({MachineState stop = MachineState.idle}) async {
    final held = platform.holdState(_espresso);
    platform.failState(_espresso, UniversalBleErrorCode.gattError);
    final espresso = requestState(MachineState.espresso);
    await time.until(() => platform.requestedStates.contains(_espresso));
    final mmr = setFan(50);
    final idle = requestState(stop);
    await time.until(() => _pendingInQueue(transport) == 2);
    held.complete();
    return (espresso, mmr, idle);
  }

  for (final stop in [MachineState.idle, MachineState.sleeping]) {
    test('a ${stop.name} cancelled on the GATT error path fails by the '
        'deadline when the link-recovery disconnect stalls, is not sent later, '
        'and the reconnect sends one idle for the lost stop', () async {
      await start();
      final stall = transport.disconnectHold = Completer<void>();
      final (espresso, mmr, cancelled) = await espressoThenFillerThenIdle(
        stop: stop,
      );

      final (outcome, elapsed) = await settled(cancelled);

      expect(outcome, isA<BleOperationCancelledException>());
      expect(elapsed, lessThan(_deadline + _margin));
      expect(platform.requestedStates, [_espresso]);

      stall.complete();
      await time.drive(() => espresso);
      await time.drive(() => mmr);
      await time.elapse(const Duration(milliseconds: 500));
      expect(platform.requestedStates, [_espresso, _idle]);
    });
  }

  test('an idle for a lost stop whose own write and late resend fail on a '
      'standing link is not sent a third time', () async {
    await start();
    final stall = transport.disconnectHold = Completer<void>();
    final (espresso, mmr, cancelled) = await espressoThenFillerThenIdle(
      stop: MachineState.sleeping,
    );
    expect(
      (await settled(cancelled)).$1,
      isA<BleOperationCancelledException>(),
    );
    platform.failState(_idle, UniversalBleErrorCode.gattError);
    final secondStall = Completer<void>();

    stall.complete();
    transport.disconnectHold = secondStall;
    await time.drive(() => espresso);
    await time.drive(() => mmr);
    await time.elapse(_deadline + _margin);
    expect(platform.requestedStates, [_espresso, _idle]);
    platform.failState(_idle, UniversalBleErrorCode.gattError);
    transport.disconnectHold = null;
    secondStall.complete();
    await time.elapse(const Duration(seconds: 3));

    expect(platform.requestedStates, [_espresso, _idle, _idle]);
  });

  test('a sleep cancelled by a queue fault is not sent when the queue '
      'recovers at the deadline, and one idle goes out for it', () async {
    const pollDeadline = Duration(milliseconds: 50);
    time = FakeTime();
    await time.drive(
      () => connect(
        const Duration(milliseconds: 20),
        stopRecoveryDeadline: pollDeadline,
      ),
    );
    addTearDown(() => time.drive(transport.stop));
    final held = platform.holdState(_espresso);
    final espresso = requestState(MachineState.espresso);
    await time.until(() => platform.requestedStates.contains(_espresso));
    final sleep = requestState(MachineState.sleeping);
    await time.until(() => _pendingInQueue(transport) == 1);

    expect(await time.drive(() => espresso), isA<TimeoutException>());
    held.complete();
    final (outcome, _) = await settled(sleep);

    expect(outcome, isA<BleOperationCancelledException>());
    await time.elapse(const Duration(milliseconds: 300));
    expect(platform.requestedStates, [_espresso, _idle]);
  });

  Future<Object?> idleTimedOutWhileLinkRecoveryStalls() async {
    platform.failState(_idle, UniversalBleErrorCode.gattError);
    final (outcome, elapsed) = await settled(requestState(MachineState.idle));
    expect(elapsed, lessThan(_deadline + _margin));
    expect(platform.requestedStates, [_idle]);
    return outcome;
  }

  test('an idle whose own write times out answers its timeout by the '
      'deadline when the link recovery is slow, and is sent again after '
      'the recovery', () async {
    await start();
    final stall = transport.disconnectHold = Completer<void>();

    final outcome = await idleTimedOutWhileLinkRecoveryStalls();

    expect(outcome, isA<BleTimeoutException>());
    stall.complete();
    await time.until(() => platform.requestedStates.length == 2);
    expect(platform.requestedStates, [_idle, _idle]);
    await time.elapse(const Duration(milliseconds: 300));
    expect(platform.requestedStates, [_idle, _idle]);
  });

  test('an idle whose own write timed out gets the result of its resend '
      'when the link recovery ends in time and the resend is slow', () async {
    await start();
    final stall = transport.disconnectHold = Completer<void>();
    platform.failState(_idle, UniversalBleErrorCode.gattError);
    final since = time.stopwatch();
    final idle = requestState(MachineState.idle);
    await time.until(() => transport.linkRecoveryStarted.isCompleted);
    UniversalBle.timeout = const Duration(seconds: 3);
    final heldResend = platform.holdState(_idle);

    stall.complete();
    await time.until(() => platform.requestedStates.length == 2);
    await time.elapse(_deadline + const Duration(milliseconds: 200));
    heldResend.complete();

    expect(await time.drive(() => idle), isNull);
    expect(since.elapsed, greaterThan(_deadline));
    expect(platform.requestedStates, [_idle, _idle]);
  });

  test('a late resend of a timed-out idle that fails again is not retried '
      'and raises no error', () async {
    await start();
    final stall = transport.disconnectHold = Completer<void>();
    expect(
      await idleTimedOutWhileLinkRecoveryStalls(),
      isA<BleTimeoutException>(),
    );
    platform.failState(_idle, UniversalBleErrorCode.gattError);

    stall.complete();
    await time.until(() => platform.requestedStates.length == 2);
    await time.elapse(const Duration(milliseconds: 500));

    expect(platform.requestedStates, [_idle, _idle]);
  });

  test('an idle whose own write timed out is not sent after a slow link '
      'recovery when the app disconnects after the timeout', () async {
    await start();
    final stall = transport.disconnectHold = Completer<void>();
    expect(
      await idleTimedOutWhileLinkRecoveryStalls(),
      isA<BleTimeoutException>(),
    );

    final disconnected = time.run(de1.disconnect);
    stall.complete();
    await time.drive(() => disconnected);
    await time.elapse(const Duration(milliseconds: 500));

    expect(platform.requestedStates, [_idle]);
  });

  test('a write without response of an idle that timed out answers by '
      'the deadline and is sent again after a slow link recovery', () async {
    time = FakeTime();
    late UnifiedDe1Transport unified;
    await time.drive(() async {
      (platform, transport) = await QueueRoutedBleTransport.start(
        newStopwatch: time.newStopwatch,
      );
      transport.queueOnConnectResponses();
      unified = UnifiedDe1Transport(
        transport: transport,
        stopRecoveryDeadline: _deadline,
        newStopwatch: time.newStopwatch,
      );
      await unified.connect();
      transport.routeWrites = true;
    });
    addTearDown(() => time.drive(transport.stop));
    final stall = transport.disconnectHold = Completer<void>();
    platform.failState(_idle, UniversalBleErrorCode.gattError);

    final (outcome, elapsed) = await settled(
      time.run(
        () => _outcome(
          unified.write(Endpoint.requestedState, Uint8List.fromList([_idle])),
        ),
      ),
    );

    expect(outcome, isA<BleTimeoutException>());
    expect(elapsed, lessThan(_deadline + _margin));
    expect(platform.requestedStates, [_idle]);
    stall.complete();
    await time.until(() => platform.requestedStates.length == 2);
    expect(platform.requestedStates, [_idle, _idle]);
  });

  test('an idle whose own write timed out is not sent after a slow link '
      'recovery when a newer espresso reached the wire', () async {
    await start();
    final stall = transport.disconnectHold = Completer<void>();
    expect(
      await idleTimedOutWhileLinkRecoveryStalls(),
      isA<BleTimeoutException>(),
    );

    expect(await time.drive(() => requestState(MachineState.espresso)), isNull);
    stall.complete();
    await time.elapse(const Duration(milliseconds: 300));

    expect(platform.requestedStates, [_idle, _espresso]);
  });

  test('an idle whose own write timed out waits after a slow link recovery '
      'for a newer espresso in flight, then is not sent', () async {
    await start();
    final stall = transport.disconnectHold = Completer<void>();
    expect(
      await idleTimedOutWhileLinkRecoveryStalls(),
      isA<BleTimeoutException>(),
    );
    UniversalBle.timeout = const Duration(seconds: 3);
    final held = platform.holdState(_espresso);
    final espresso = requestState(MachineState.espresso);
    await time.until(() => platform.requestedStates.contains(_espresso));

    stall.complete();
    await time.elapse(const Duration(milliseconds: 300));
    expect(platform.requestedStates, [_idle, _espresso]);
    held.complete();

    expect(await time.drive(() => espresso), isNull);
    await time.elapse(const Duration(milliseconds: 300));
    expect(platform.requestedStates, [_idle, _espresso]);
  });

  test('an idle that waits for a newer dispatched espresso fails by the '
      'deadline and is not sent after it', () async {
    await start();
    final recovery = transport.disconnectHold = Completer<void>();
    final (first, mmr, idle) = await espressoThenFillerThenIdle();
    await time.until(() => transport.linkRecoveryStarted.isCompleted);
    final failedAt = time.stopwatch();

    UniversalBle.timeout = const Duration(seconds: 3);
    final heldMmrRelease = platform.mmrHold = Completer<void>();
    final heldMmr = setFan(51);
    await time.until(() => platform.mmrWrites >= 1);
    final second = requestState(MachineState.espresso);
    await time.until(() => _pendingInQueue(transport) == 1);
    recovery.complete();

    final (outcome, _) = await settled(idle);

    expect(outcome, isA<BleOperationCancelledException>());
    expect(failedAt.elapsed, lessThan(_deadline + _margin));
    expect(platform.requestedStates, [_espresso]);

    heldMmrRelease.complete();
    await time.drive(() => first);
    await time.drive(() => second);
    await time.drive(() => heldMmr);
    await time.drive(() => mmr);
    await time.elapse(const Duration(milliseconds: 500));
    expect(platform.requestedStates, isNot(contains(_idle)));
  });

  test('a sleep cancelled by a queue fault fails by the deadline when the '
      'queue recovery disconnect stalls, and is not sent later', () async {
    time = FakeTime();
    await time.drive(() => connect(const Duration(seconds: 5)));
    addTearDown(() => time.drive(transport.stop));
    platform.holdState(_espresso);
    final espresso = requestState(MachineState.espresso);
    await time.until(() => platform.requestedStates.contains(_espresso));
    expect(await time.drive(() => espresso), isA<TimeoutException>());
    final stall = platform.connectionStateStall = Completer<void>();
    addTearDown(() {
      if (!stall.isCompleted) stall.complete();
    });

    final (outcome, elapsed) = await settled(
      requestState(MachineState.sleeping),
    );

    expect(outcome, isA<BleOperationCancelledException>());
    expect(elapsed, lessThan(_deadline + _margin));
    expect(platform.requestedStates, [_espresso]);

    stall.complete();
    await time.elapse(const Duration(milliseconds: 500));
    expect(platform.connectionStateResult, BleConnectionState.disconnected);
    expect(platform.requestedStates, [_espresso]);
  });
}
