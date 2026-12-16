import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/transport/ble_timeout_exception.dart';
import 'package:reaprime/src/models/errors.dart';

import '../../../../../../helpers/fake_ble_transport.dart';

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

final class _TimeoutOnceTransport extends FakeBleTransport {
  int? timeoutStateByte;
  Completer<void>? disconnectHold;
  final Completer<void> recoveryStarted = Completer<void>();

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
    if (characteristicUUID == Endpoint.requestedState.uuid &&
        data.first == timeoutStateByte) {
      timeoutStateByte = null;
      throw BleTimeoutException('state write after dispatch');
    }
  }

  @override
  Future<void> disconnect() async {
    if (!recoveryStarted.isCompleted) recoveryStarted.complete();
    final hold = disconnectHold;
    if (hold != null) await hold.future;
    await super.disconnect();
  }
}

void main() {
  late _TimeoutOnceTransport transport;
  late UnifiedDe1 de1;

  setUp(() async {
    transport = _TimeoutOnceTransport();
    addTearDown(transport.dispose);
    transport.queueOnConnectResponses();
    de1 = UnifiedDe1(transport: transport);
    await de1.onConnect();
    transport.writes.clear();
  });

  List<int> requestedStates() => [
    for (final w in transport.writes)
      if (w.characteristicUUID == Endpoint.requestedState.uuid) w.data.first,
  ];

  for (final state in [
    MachineState.espresso,
    MachineState.steam,
    MachineState.calibration,
    MachineState.selfTest,
  ]) {
    test('idle during the BLE recovery of a timed-out ${state.name} write '
        'keeps ${state.name} from a retry', () async {
      transport.timeoutStateByte = _code(state);
      final hold = transport.disconnectHold = Completer<void>();

      final request = de1
          .requestState(state)
          .then<Object?>((_) => null, onError: (Object e) => e);
      await transport.recoveryStarted.future;
      final idle = de1
          .requestState(MachineState.idle)
          .then<Object?>((_) => null, onError: (Object e) => e);
      hold.complete();

      expect(await request, isA<De1WriteSupersededException>());
      await idle;
      final states = requestedStates();
      expect(states.where((s) => s == _code(state)), hasLength(1));
      final lastIdle = states.lastIndexOf(_code(MachineState.idle));
      if (lastIdle >= 0) {
        expect(states.sublist(lastIdle + 1), isEmpty);
      }
    });
  }

  test('a timed-out espresso write with no idle is retried once', () async {
    transport.timeoutStateByte = _code(MachineState.espresso);

    await de1.requestState(MachineState.espresso);

    expect(requestedStates(), [
      _code(MachineState.espresso),
      _code(MachineState.espresso),
    ]);
  });

  test('a timed-out sleep write is retried after idle', () async {
    transport.timeoutStateByte = _code(MachineState.sleeping);
    final hold = transport.disconnectHold = Completer<void>();

    final sleep = de1.requestState(MachineState.sleeping);
    await transport.recoveryStarted.future;
    final idle = de1
        .requestState(MachineState.idle)
        .then<Object?>((_) => null, onError: (Object e) => e);
    hold.complete();

    await sleep;
    await idle;
    expect(
      requestedStates().where((s) => s == _code(MachineState.sleeping)),
      hasLength(2),
    );
  });
}
