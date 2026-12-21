import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/device.dart' show ConnectionState;
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/pending_stops.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1_transport.dart'
    show defaultStopRecoveryDeadline;
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/transport/ble_transport.dart';
import 'package:reaprime/src/services/ble/ble_admission_transport.dart';
import 'package:universal_ble/universal_ble.dart';

import '../../../../../../helpers/fake_time.dart';
import '../../../../../../helpers/queue_fault_ble.dart';

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

final int _espresso = _code(MachineState.espresso);
final int _idle = _code(MachineState.idle);

Future<Object?> _outcome(Future<void> request) =>
    request.then<Object?>((_) => null, onError: (Object e) => e);

int _pendingInQueue(QueueRoutedBleTransport transport) =>
    UniversalBle.getQueueDiagnostics(transport.ble.id).pendingOperations;

void main() {
  for (final admission in [false, true]) {
    group(
      admission
          ? 'through the BLE admission transport'
          : 'on the BLE transport',
      () => _queueFaultTests(admission: admission),
    );
  }
}

void _queueFaultTests({required bool admission}) {
  late QueueFaultBlePlatform platform;
  late QueueRoutedBleTransport transport;
  late BLETransport machineTransport;
  late UnifiedDe1 de1;
  late FakeTime time;
  late PendingStops pendingStops;
  ConnectionState? linkState;

  Future<void> start() async {
    time = FakeTime();
    pendingStops = PendingStops();
    await time.drive(() async {
      (platform, transport) = await QueueRoutedBleTransport.start(
        newStopwatch: time.newStopwatch,
      );
      transport.queueOnConnectResponses();
      machineTransport = admission
          ? BleAdmissionTransport(
              transport: transport,
              reserve: Object.new,
              release: (_) {},
            )
          : transport;
      de1 = UnifiedDe1(
        transport: machineTransport,
        newStopwatch: time.newStopwatch,
        pendingStops: pendingStops,
      );
      await de1.onConnect();
      transport.routeWrites = true;
      transport.linkRecoveryThroughBle = true;
      final link = transport.ble.connectionState.listen((s) => linkState = s);
      addTearDown(link.cancel);
    });
    addTearDown(() => time.drive(transport.stop));
  }

  Future<Object?> requestState(MachineState state) =>
      time.run(() => _outcome(de1.requestState(state)));

  Future<void> linkDown() =>
      time.until(() => linkState == ConnectionState.disconnected);

  Future<void> reconnect(UnifiedDe1 machine) async {
    transport.queueOnConnectResponses();
    await time.drive(machine.onConnect);
    await time.elapse(const Duration(milliseconds: 300));
  }

  group('a stop whose own write faults the queue, then the recovery '
      'disconnect drops the link', () {
    for (final stop in [MachineState.idle, MachineState.sleeping]) {
      Future<void> stopLostWithTheLink() async {
        await start();
        platform.holdState(_code(stop));
        expect(await time.drive(() => requestState(stop)), isNotNull);
        await linkDown();
      }

      test('a ${stop.name}: the same machine sends one idle when it '
          'connects again', () async {
        await stopLostWithTheLink();
        expect(platform.requestedStates, [_code(stop)]);

        await reconnect(de1);

        expect(platform.requestedStates, [_code(stop), _idle]);
      });

      test('a ${stop.name}: a new machine object sends one idle when it '
          'connects', () async {
        await stopLostWithTheLink();

        await reconnect(
          UnifiedDe1(
            transport: machineTransport,
            newStopwatch: time.newStopwatch,
            pendingStops: pendingStops,
          ),
        );

        expect(platform.requestedStates, [_code(stop), _idle]);
      });
    }

    test('a newer start before the reconnect stops the idle', () async {
      await start();
      platform.holdState(_code(MachineState.sleeping));
      await time.drive(() => requestState(MachineState.sleeping));
      await linkDown();
      await time.drive(() => requestState(MachineState.espresso));

      await reconnect(de1);

      expect(platform.requestedStates, [_code(MachineState.sleeping)]);
    });
  });

  test('a stop whose own write times out sends no idle when the queue '
      'recovers on the live link', () async {
    await start();
    final held = platform.holdState(_code(MachineState.sleeping));
    expect(
      await time.drive(() => requestState(MachineState.sleeping)),
      isNotNull,
    );

    held.complete();
    await time.elapse(const Duration(seconds: 1));

    expect(linkState, ConnectionState.connected);
    expect(platform.requestedStates, [_code(MachineState.sleeping)]);
    expect(pendingStops.isPending(transport.id), isFalse);
  });

  group('a cancelled stop that expires while the recovery disconnect '
      'fails', () {
    test('sends one idle when the queue drains on the live link', () async {
      await start();
      final held = platform.holdState(_espresso);
      final espresso = requestState(MachineState.espresso);
      await time.until(() => platform.requestedStates.contains(_espresso));
      final sleep = requestState(MachineState.sleeping);
      await time.until(() => _pendingInQueue(transport) == 1);
      await time.drive(() => espresso);
      final stall = platform.connectionStateStall = Completer<void>();
      addTearDown(() {
        if (!stall.isCompleted) stall.complete();
        if (!held.isCompleted) held.complete();
      });
      final (outcome, _) = await time.settled(
        sleep,
        within: defaultStopRecoveryDeadline + const Duration(seconds: 1),
      );
      expect(outcome, isNotNull);
      expect(platform.requestedStates, [_espresso]);

      held.complete();
      await time.elapse(const Duration(seconds: 1));

      expect(linkState, ConnectionState.connected);
      expect(platform.requestedStates, [_espresso, _idle]);
    });
  });
}
