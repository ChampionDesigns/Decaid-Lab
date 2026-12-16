import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/de1_rawmessage.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/errors.dart';

import '../../../../../../helpers/profile_upload_transport.dart';

void main() {
  late ProfileUploadBleTransport transport;
  late UnifiedDe1 de1;

  setUp(() async {
    transport = ProfileUploadBleTransport()
      ..queueOnConnectResponses(ghcInfo: 0x04, cpuFirmwareBuild: 1300);
    de1 = UnifiedDe1(transport: transport);
    await de1.onConnect();
    final subscription = de1.currentSnapshot.listen((_) {});
    addTearDown(subscription.cancel);
    transport.emitNotification(Endpoint.stateInfo, [0x02, 0x01, 0]);
    transport.emitNotification(Endpoint.shotSample, List<int>.filled(20, 0));
    await pumpEventQueue();
    transport.writes.clear();
  });

  tearDown(() => transport.dispose());

  List<int> requestedStates() => [
    for (final w in transport.writes)
      if (w.characteristicUUID == Endpoint.requestedState.uuid) w.data.first,
  ];

  int code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

  for (final state in [
    MachineState.cleaning,
    MachineState.descaling,
    MachineState.airPurge,
  ]) {
    test('idle during the cold ${state.name} workaround keeps '
        '${state.name} off the wire', () async {
      final uploaded = awaitProfileEnd(transport.profilePayloads, 1);
      final maintenance = de1
          .requestState(state)
          .then<Object?>((_) => null, onError: (Object e) => e);
      await uploaded;

      await de1.requestState(MachineState.idle);

      expect(await maintenance, isA<De1WriteSupersededException>());
      expect(requestedStates(), [code(MachineState.idle)]);
    });
  }

  test('a raw idle write during the cold cleaning workaround keeps '
      'cleaning off the wire', () async {
    final uploaded = awaitProfileEnd(transport.profilePayloads, 1);
    final maintenance = de1
        .requestState(MachineState.cleaning)
        .then<Object?>((_) => null, onError: (Object e) => e);
    await uploaded;

    de1.sendRawMessage(
      De1RawMessage(
        type: De1RawMessageType.request,
        operation: De1RawOperationType.write,
        characteristicUUID: Endpoint.requestedState.uuid,
        payload: '02',
      ),
    );

    expect(await maintenance, isA<De1WriteSupersededException>());
    expect(requestedStates(), [code(MachineState.idle)]);
  });

  for (final state in [
    MachineState.cleaning,
    MachineState.descaling,
    MachineState.airPurge,
  ]) {
    test('sleep during the cold ${state.name} workaround keeps '
        '${state.name} off the wire', () async {
      final uploaded = awaitProfileEnd(transport.profilePayloads, 1);
      final maintenance = de1
          .requestState(state)
          .then<Object?>((_) => null, onError: (Object e) => e);
      await uploaded;

      await de1.requestState(MachineState.sleeping);

      expect(await maintenance, isA<De1WriteSupersededException>());
      expect(requestedStates(), [code(MachineState.sleeping)]);
    });
  }

  test('a raw sleep write during the cold cleaning workaround keeps '
      'cleaning off the wire', () async {
    final uploaded = awaitProfileEnd(transport.profilePayloads, 1);
    final maintenance = de1
        .requestState(MachineState.cleaning)
        .then<Object?>((_) => null, onError: (Object e) => e);
    await uploaded;

    de1.sendRawMessage(
      De1RawMessage(
        type: De1RawMessageType.request,
        operation: De1RawOperationType.write,
        characteristicUUID: Endpoint.requestedState.uuid,
        payload: '00',
      ),
    );

    expect(await maintenance, isA<De1WriteSupersededException>());
    expect(requestedStates(), [code(MachineState.sleeping)]);
  });

  test('two overlapping idle requests both complete', () async {
    final first = de1.requestState(MachineState.idle);
    final second = de1.requestState(MachineState.idle);

    await expectLater(Future.wait([first, second]), completes);
    expect(requestedStates(), [
      code(MachineState.idle),
      code(MachineState.idle),
    ]);
  });

  test('the cold workaround still sends the state with no idle', () async {
    await de1.requestState(MachineState.cleaning);

    expect(requestedStates(), [code(MachineState.cleaning)]);
  });
}
