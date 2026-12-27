import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/models/device/guided_descale.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle_mmr.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/machine.dart';

import '../helpers/fake_ble_transport.dart';

const _limit = Duration(seconds: 6);

void main() {
  late FakeBleTransport transport;
  late De1Controller controller;

  setUp(() async {
    transport = FakeBleTransport();
    transport.queueOnConnectResponses(v13Model: 128);
    transport.queuePaletteHydrationResponses();
    transport.queueMmrResponseInt(BengleMmr.featureCaps, 0x4);
    for (final item in [
      MMRItem.targetSteamFlow,
      MMRItem.hotWaterFlowRate,
      MMRItem.flushFlowRate,
      MMRItem.flushTimeout,
      MMRItem.flushTemp,
    ]) {
      transport.queueMmrResponseInt(item, 0);
    }
    final bengle = Bengle(transport: transport);
    addTearDown(bengle.dispose);
    controller = De1Controller(controller: DeviceController(const []));
    addTearDown(controller.dispose);
    await controller.connectToDe1(bengle).timeout(_limit);
    await transport.completeStepShaperConnectRead();
    final generation = controller.connectionGeneration;
    await controller.initSettled
        .firstWhere((settled) => settled == generation)
        .timeout(_limit);
    transport.emitNotification(Endpoint.stateInfo, [
      De1StateEnum.idle.hexValue,
      0,
    ]);
    await pumpEventQueue();
    transport.writes.clear();
  });

  List<int> stateRequests() => transport.writes
      .where((w) => w.characteristicUUID == Endpoint.requestedState.uuid)
      .map((w) => w.data.single)
      .toList();

  Future<({Completer<void> release, Future<void> done})> holdQueue() async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final done = controller.runDeviceWrite((_) async {
      entered.complete();
      await release.future;
    });
    await entered.future.timeout(_limit);
    return (release: release, done: done);
  }

  test('a request for idle is the last request after a start waits', () async {
    final hold = await holdQueue();
    final start = controller
        .requestGuidedDescaleStart(GuidedDescalePhase.acid)
        .then<Object?>((_) => null, onError: (Object error) => error);
    final idle = controller.requestMachineState(MachineState.idle);
    hold.release.complete();
    await Future.wait([hold.done, start, idle]).timeout(_limit);

    expect(stateRequests().last, 0x02);
  });

  test('a second start is refused while the first one waits', () async {
    final hold = await holdQueue();
    final first = controller.requestGuidedDescaleStart(GuidedDescalePhase.acid);
    await expectLater(
      controller.requestGuidedDescaleStart(GuidedDescalePhase.rinse),
      throwsA(isA<GuidedDescaleStartPendingException>()),
    );
    hold.release.complete();
    await Future.wait([hold.done, first]).timeout(_limit);

    expect(stateRequests(), [0x0A]);
  });

  test('a button request and a step skip do not read the status', () async {
    await controller.requestMachineState(MachineState.hotWater);
    expect(await controller.requestShotStepSkip(() => true), isTrue);

    expect(transport.writes, hasLength(2));
    expect(stateRequests(), [0x06, 0x0E]);
  });

  test('an automatic request reads the status one time', () async {
    transport.queueMmrResponseRaw(BengleMmr.descaleStatus, List.filled(16, 0));
    expect(
      await controller.requestMachineStateIf(MachineState.sleeping, () => true),
      isTrue,
    );

    expect(transport.writes, hasLength(2));
    expect(transport.writes.first.data.sublist(0, 4), [3, 0x80, 0x3A, 0xF0]);
    expect(stateRequests(), [0x00]);
  });
}
