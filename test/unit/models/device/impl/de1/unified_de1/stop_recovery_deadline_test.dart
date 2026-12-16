import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/transport/ble_operation_cancelled_exception.dart';
import 'package:reaprime/src/models/device/transport/ble_timeout_exception.dart';
import 'package:universal_ble/universal_ble.dart';

import '../../../../../../helpers/queue_fault_ble.dart';

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

final int _espresso = _code(MachineState.espresso);
final int _idle = _code(MachineState.idle);

const _deadline = Duration(milliseconds: 800);
const _margin = Duration(milliseconds: 700);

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

Future<(Object?, Duration)> _settled(Future<Object?> request) async {
  final since = Stopwatch()..start();
  final outcome = await request.timeout(
    _deadline + _margin,
    onTimeout: () => 'still pending',
  );
  return (outcome, since.elapsed);
}

void main() {
  late QueueFaultBlePlatform platform;
  late QueueRoutedBleTransport transport;
  late UnifiedDe1 de1;

  Future<void> start({
    Duration faultRecoveryDisconnectTimeout = const Duration(milliseconds: 20),
  }) async {
    (platform, transport) = await QueueRoutedBleTransport.start(
      faultRecoveryDisconnectTimeout: faultRecoveryDisconnectTimeout,
    );
    addTearDown(transport.stop);
    transport.queueOnConnectResponses();
    de1 = UnifiedDe1(transport: transport, stopRecoveryDeadline: _deadline);
    await de1.onConnect();
    transport.routeWrites = true;
  }

  Future<(Future<Object?>, Future<Object?>, Future<Object?>)>
  espressoThenFillerThenIdle() async {
    final held = platform.holdState(_espresso);
    platform.failState(_espresso, UniversalBleErrorCode.gattError);
    final espresso = _outcome(de1.requestState(MachineState.espresso));
    await _until(() => platform.requestedStates.contains(_espresso));
    final mmr = _outcome(de1.setFanThreshhold(50));
    final idle = _outcome(de1.requestState(MachineState.idle));
    await _until(() => _pendingInQueue(transport) == 2);
    held.complete();
    return (espresso, mmr, idle);
  }

  test('an idle cancelled on the GATT error path fails by the deadline when '
      'the link-recovery disconnect stalls, and is not sent later', () async {
    await start();
    final stall = transport.disconnectHold = Completer<void>();
    final (espresso, mmr, idle) = await espressoThenFillerThenIdle();

    final (outcome, elapsed) = await _settled(idle);

    expect(outcome, isA<BleOperationCancelledException>());
    expect(elapsed, lessThan(_deadline + _margin));
    expect(platform.requestedStates, [_espresso]);

    stall.complete();
    await espresso;
    await mmr;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(platform.requestedStates, [_espresso]);
  });

  test('an idle whose own write times out fails by the deadline when the '
      'link-recovery disconnect stalls, and is not sent later', () async {
    await start();
    final stall = transport.disconnectHold = Completer<void>();
    platform.failState(_idle, UniversalBleErrorCode.gattError);

    final (outcome, elapsed) = await _settled(
      _outcome(de1.requestState(MachineState.idle)),
    );

    expect(outcome, isA<BleTimeoutException>());
    expect(elapsed, lessThan(_deadline + _margin));
    expect(platform.requestedStates, [_idle]);

    stall.complete();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(platform.requestedStates, [_idle]);
  });

  test('an idle that waits for a newer dispatched espresso fails by the '
      'deadline and is not sent after it', () async {
    await start();
    final recovery = transport.disconnectHold = Completer<void>();
    final (first, mmr, idle) = await espressoThenFillerThenIdle();
    await transport.linkRecoveryStarted.future;
    final failedAt = Stopwatch()..start();

    UniversalBle.timeout = const Duration(seconds: 3);
    final heldMmrRelease = platform.mmrHold = Completer<void>();
    final heldMmr = _outcome(de1.setFanThreshhold(51));
    await _until(() => platform.mmrWrites >= 1);
    final second = _outcome(de1.requestState(MachineState.espresso));
    await _until(() => _pendingInQueue(transport) == 1);
    recovery.complete();

    final outcome = await idle.timeout(
      _deadline + _margin,
      onTimeout: () => 'still pending',
    );

    expect(outcome, isA<BleOperationCancelledException>());
    expect(failedAt.elapsed, lessThan(_deadline + _margin));
    expect(platform.requestedStates, [_espresso]);

    heldMmrRelease.complete();
    await first;
    await second;
    await heldMmr;
    await mmr;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(platform.requestedStates, isNot(contains(_idle)));
  });

  test('a sleep cancelled by a queue fault fails by the deadline when the '
      'queue recovery disconnect stalls, and is not sent later', () async {
    await start(faultRecoveryDisconnectTimeout: const Duration(seconds: 5));
    platform.holdState(_espresso);
    final espresso = _outcome(de1.requestState(MachineState.espresso));
    await _until(() => platform.requestedStates.contains(_espresso));
    expect(await espresso, isA<TimeoutException>());
    final stall = platform.connectionStateStall = Completer<void>();
    addTearDown(() {
      if (!stall.isCompleted) stall.complete();
    });

    final (outcome, elapsed) = await _settled(
      _outcome(de1.requestState(MachineState.sleeping)),
    );

    expect(outcome, isA<BleOperationCancelledException>());
    expect(elapsed, lessThan(_deadline + _margin));
    expect(platform.requestedStates, [_espresso]);

    stall.complete();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(platform.requestedStates, [_espresso]);
  });
}
