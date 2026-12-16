import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/transport/ble_operation_cancelled_exception.dart';
import 'package:universal_ble/universal_ble.dart';

import '../../../../../../helpers/fake_time.dart';
import '../../../../../../helpers/queue_fault_ble.dart';

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

final int _espresso = _code(MachineState.espresso);
final int _idle = _code(MachineState.idle);

const _deadline = Duration(seconds: 10);
const _margin = Duration(milliseconds: 300);

Future<Object?> _outcome(Future<void> request) =>
    request.then<Object?>((_) => null, onError: (Object e) => e);

int _pendingInQueue(QueueRoutedBleTransport transport) =>
    UniversalBle.getQueueDiagnostics(transport.ble.id).pendingOperations;

void main() {
  late QueueFaultBlePlatform platform;
  late QueueRoutedBleTransport transport;
  late UnifiedDe1 de1;
  late FakeTime time;
  var wallClockStep = Duration.zero;

  T onSteppedWallClock<T>(T Function() body) {
    final timerClock = clock;
    return withClock(Clock(() => timerClock.now().add(wallClockStep)), body);
  }

  Future<void> start() async {
    wallClockStep = Duration.zero;
    time = FakeTime();
    await time.drive(
      () => onSteppedWallClock(() async {
        (platform, transport) = await QueueRoutedBleTransport.start(
          newStopwatch: time.newStopwatch,
        );
        transport.queueOnConnectResponses();
        de1 = UnifiedDe1(transport: transport, newStopwatch: time.newStopwatch);
        await de1.onConnect();
        transport.routeWrites = true;
      }),
    );
    addTearDown(() => time.drive(transport.stop));
  }

  Future<Object?> requestState(MachineState state) => time.run(
    () => onSteppedWallClock(() => _outcome(de1.requestState(state))),
  );

  Future<Object?> setFan(int threshold) => time.run(
    () => onSteppedWallClock(() => _outcome(de1.setFanThreshhold(threshold))),
  );

  Future<(Future<Object?>, Future<Object?>, Future<Object?>)>
  idleCancelledByGattError() async {
    final held = platform.holdState(_espresso);
    platform.failState(_espresso, UniversalBleErrorCode.gattError);
    final espresso = requestState(MachineState.espresso);
    await time.until(() => platform.requestedStates.contains(_espresso));
    final mmr = setFan(50);
    final idle = requestState(MachineState.idle);
    await time.until(() => _pendingInQueue(transport) == 2);
    held.complete();
    await time.until(() => transport.linkRecoveryStarted.isCompleted);
    return (espresso, mmr, idle);
  }

  test('an idle cancelled by a GATT error is sent after a 2 s link recovery '
      'when the wall clock steps 8 s forward during it', () async {
    await start();
    final recovery = transport.disconnectHold = Completer<void>();
    final (espresso, mmr, idle) = await idleCancelledByGattError();

    await time.elapse(const Duration(seconds: 1));
    wallClockStep = const Duration(seconds: 8);
    await time.elapse(const Duration(seconds: 1));
    recovery.complete();

    expect(await time.drive(() => idle), isNull);
    expect(platform.requestedStates, [_espresso, _idle]);
    await time.drive(() => espresso);
    await time.drive(() => mmr);
  });

  test('an idle that waits for a newer espresso fails at the 10 s deadline '
      'of timer time when the wall clock steps 3 s back', () async {
    await start();
    final recovery = transport.disconnectHold = Completer<void>();
    final (first, mmr, idle) = await idleCancelledByGattError();
    final sinceFailure = time.newStopwatch()..start();

    await time.elapse(const Duration(seconds: 1));
    wallClockStep = const Duration(seconds: -3);
    UniversalBle.timeout = const Duration(seconds: 30);
    final heldMmrRelease = platform.mmrHold = Completer<void>();
    final heldMmr = setFan(51);
    await time.until(() => platform.mmrWrites >= 1);
    final second = requestState(MachineState.espresso);
    await time.until(() => _pendingInQueue(transport) == 1);
    recovery.complete();

    final (outcome, _) = await time.settled(
      idle,
      within: _deadline + const Duration(seconds: 5),
    );

    expect(outcome, isA<BleOperationCancelledException>());
    expect(sinceFailure.elapsed, greaterThanOrEqualTo(_deadline - _margin));
    expect(sinceFailure.elapsed, lessThan(_deadline + _margin));
    expect(platform.requestedStates, [_espresso]);

    heldMmrRelease.complete();
    await time.drive(() => first);
    await time.drive(() => second);
    await time.drive(() => heldMmr);
    await time.drive(() => mmr);
  });

  test('the BLE fault-recovery grace disconnects a stuck write after its '
      'grace of timer time when the wall clock steps 3 s back', () async {
    await start();
    platform.holdState(_espresso);
    final espresso = requestState(MachineState.espresso);
    await time.until(() => platform.requestedStates.contains(_espresso));
    expect(await time.drive(() => espresso), isA<TimeoutException>());
    wallClockStep = const Duration(seconds: -3);

    await time.elapse(queueFaultRecoveryGrace + _margin);

    expect(platform.connectionStateResult, BleConnectionState.disconnected);
  });

  test('the BLE fault-recovery grace keeps the link for its grace of timer '
      'time when the wall clock steps 8 s forward', () async {
    await start();
    platform.holdState(_espresso);
    final espresso = requestState(MachineState.espresso);
    await time.until(() => platform.requestedStates.contains(_espresso));
    expect(await time.drive(() => espresso), isA<TimeoutException>());
    wallClockStep = const Duration(seconds: 8);

    await time.elapse(
      queueFaultRecoveryGrace - const Duration(milliseconds: 100),
    );
    expect(platform.connectionStateResult, BleConnectionState.connected);

    await time.elapse(_margin);
    expect(platform.connectionStateResult, BleConnectionState.disconnected);
  });
}
