import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle_mmr.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/models/device/de1_rawmessage.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/transport/ble_timeout_exception.dart';
import 'package:reaprime/src/models/errors.dart';

import '../helpers/fake_ble_transport.dart';
import '../helpers/mock_device_discovery_service.dart';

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

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

De1RawMessage _rawStateWrite(String payload) => De1RawMessage(
  type: De1RawMessageType.request,
  operation: De1RawOperationType.write,
  characteristicUUID: Endpoint.requestedState.uuid,
  payload: payload,
);

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

Future<Object?> _outcome(Future<void> request) =>
    request.then<Object?>((_) => null, onError: (Object e) => e);

void main() {
  late _TimeoutOnceTransport transport;
  late De1Controller controller;

  setUp(() async {
    transport = _TimeoutOnceTransport();
    addTearDown(transport.dispose);
    final bengle = Bengle(transport: transport);
    transport.queueOnConnectResponses(v13Model: 128, featureCaps: 0x3);
    transport.queuePaletteHydrationResponses();
    transport.queueMmrResponseIntSequence(BengleMmr.pumpPurgeStatus, const [
      0x101,
      0x101,
      0x101,
    ]);
    final deviceController = DeviceController([MockDeviceDiscoveryService()]);
    await deviceController.initialize();
    controller = De1Controller(controller: deviceController);
    await controller.connectToDe1(bengle);
    await transport.completeStepShaperConnectRead();
    addTearDown(bengle.onDisconnect);
    transport.writes.clear();
  });

  List<int> requestedStates() => [
    for (final w in transport.writes)
      if (w.characteristicUUID == Endpoint.requestedState.uuid) w.data.first,
  ];

  for (final stop in [MachineState.idle, MachineState.sleeping]) {
    test('a typed ${stop.name} during the BLE recovery of a timed-out typed '
        'espresso goes out and the espresso is not retried', () async {
      transport.timeoutStateByte = _code(MachineState.espresso);
      final hold = transport.disconnectHold = Completer<void>();
      final espresso = _outcome(
        controller.requestMachineState(MachineState.espresso),
      );
      await transport.recoveryStarted.future;

      final stopped = _outcome(controller.requestMachineState(stop));
      await _settle();
      hold.complete();

      expect(await espresso, isA<De1WriteSupersededException>());
      expect(await stopped, isNull);
      await _settle();
      expect(requestedStates(), [_code(MachineState.espresso), _code(stop)]);
    });
  }

  for (final (label, sendStop) in [
    (
      'typed sleep',
      (De1Controller c) => c.requestMachineState(MachineState.sleeping),
    ),
    (
      'typed idle',
      (De1Controller c) => c.requestMachineState(MachineState.idle),
    ),
    ('raw sleep', (De1Controller c) => c.sendRawMessage(_rawStateWrite('00'))),
    ('raw idle', (De1Controller c) => c.sendRawMessage(_rawStateWrite('02'))),
  ]) {
    test('a raw espresso that waits in the raw stream is refused by a '
        '$label', () async {
      final espresso = _outcome(
        controller.sendRawMessage(_rawStateWrite('04')),
      );
      final stopped = _outcome(sendStop(controller));

      expect(await espresso, isNull);
      expect(await stopped, isNull);
      await _settle();
      expect(requestedStates(), hasLength(1));
      expect(requestedStates().single, isNot(_code(MachineState.espresso)));
    });
  }

  test('a raw espresso after a raw sleep is sent', () async {
    await controller.sendRawMessage(_rawStateWrite('00'));
    await _settle();
    await controller.sendRawMessage(_rawStateWrite('04'));
    await _settle();

    expect(requestedStates(), [
      _code(MachineState.sleeping),
      _code(MachineState.espresso),
    ]);
  });

  test('a typed espresso after a typed sleep is sent', () async {
    await controller.requestMachineState(MachineState.sleeping);
    await controller.requestMachineState(MachineState.espresso);

    expect(requestedStates(), [
      _code(MachineState.sleeping),
      _code(MachineState.espresso),
    ]);
  });
}
