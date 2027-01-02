import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/device.dart';
import 'package:reaprime/src/models/device/device_implementation.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/bengle_shot_sample.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/transport/ble_timeout_exception.dart';

import '../../helpers/fake_ble_transport.dart';

class _RecoveringSnapshotTransport extends FakeBleTransport {
  bool failNextStateWrite = false;

  @override
  Future<void> connect() async {
    await super.connect();
    emitConnectionState(ConnectionState.connected);
  }

  @override
  Future<void> disconnect() async {
    await super.disconnect();
    emitConnectionState(ConnectionState.disconnected);
  }

  @override
  Future<void> write(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    bool withResponse = true,
    Duration? timeout,
  }) async {
    if (failNextStateWrite &&
        characteristicUUID == Endpoint.requestedState.uuid) {
      failNextStateWrite = false;
      throw BleTimeoutException('write');
    }
    await super.write(
      serviceUUID,
      characteristicUUID,
      data,
      withResponse: withResponse,
      timeout: timeout,
    );
  }
}

class _SampleStreamTransport extends _RecoveringSnapshotTransport {
  final List<String> notificationCalls = [];
  Object? unsubscribeError;

  void _record(String call, String characteristicUUID) {
    final endpoint = Endpoint.values.firstWhere(
      (endpoint) => endpoint.uuid == characteristicUUID,
    );
    notificationCalls.add('$call ${endpoint.name}');
  }

  List<String> get sampleStreamCalls => [
    for (final call in notificationCalls)
      if (call.toLowerCase().endsWith('shotsample')) call,
  ];

  @override
  Future<void> subscribe(
    String serviceUUID,
    String characteristicUUID,
    void Function(Uint8List) callback,
  ) async {
    await super.subscribe(serviceUUID, characteristicUUID, callback);
    _record('subscribe', characteristicUUID);
  }

  @override
  Future<void> unsubscribe(
    String serviceUUID,
    String characteristicUUID,
  ) async {
    _record('unsubscribe', characteristicUUID);
    final error = unsubscribeError;
    if (error != null) throw error;
    await super.unsubscribe(serviceUUID, characteristicUUID);
  }
}

const _oneBengleSampleStream = [
  'subscribe shotSample',
  'subscribe bengleShotSample',
  'unsubscribe shotSample',
];

void _sampleStreamTests() {
  late _SampleStreamTransport ble;

  Future<_SnapshotMachine> connect({required bool bengle}) async {
    final machine = _SnapshotMachine(transport: ble, bengle: bengle);
    addTearDown(machine.dispose);
    await machine.onConnect();
    return machine;
  }

  setUp(() => ble = _SampleStreamTransport()..queueOnConnectResponses());

  test('a Bengle over BLE ends with only its own sample stream', () async {
    await connect(bengle: true);

    expect(ble.sampleStreamCalls, _oneBengleSampleStream);
  });

  test('a Bengle over BLE has one sample stream after a recovery', () async {
    final machine = await connect(bengle: true);
    ble.notificationCalls.clear();

    ble.failNextStateWrite = true;
    await machine.requestState(MachineState.idle);

    expect(ble.connectCalls, 2);
    expect(ble.notificationCalls, [
      'subscribe stateInfo',
      'subscribe bengleShotSample',
      'subscribe waterLevels',
      'subscribe shotSettings',
      'subscribe readFromMMR',
      'subscribe fwMapRequest',
      'subscribe calibration',
    ]);
  });

  test('a DE1 over BLE keeps its sample stream', () async {
    await connect(bengle: false);

    expect(ble.sampleStreamCalls, ['subscribe shotSample']);
  });

  test(
    'a failed unsubscribe keeps the Bengle connected with samples',
    () async {
      ble.unsubscribeError = BleTimeoutException('unsubscribe');
      final machine = await connect(bengle: true);
      final values = <MachineSnapshot>[];
      final subscription = machine.currentSnapshot.listen(values.add);
      addTearDown(subscription.cancel);
      await pumpEventQueue();

      ble.emitNotification(Endpoint.bengleShotSample, _sample(1, true));
      await pumpEventQueue();

      expect(ble.sampleStreamCalls, _oneBengleSampleStream);
      expect(values.single.pressure, 1);
      expect(ble.disconnectCalls, 0);
    },
  );
}

void _automaticRecoveryTests(bool bengle) {
  test(
    'snapshot bengle=$bengle timeout recovery rejects previous-session replay',
    () async {
      final ble = _RecoveringSnapshotTransport()..queueOnConnectResponses();
      final machine = _SnapshotMachine(transport: ble, bengle: bengle);
      addTearDown(machine.dispose);
      await machine.onConnect();
      final endpoint = bengle ? Endpoint.bengleShotSample : Endpoint.shotSample;
      final oldValues = <MachineSnapshot>[];
      final old = machine.currentSnapshot.listen(oldValues.add);
      addTearDown(old.cancel);
      await pumpEventQueue();
      ble.emitNotification(endpoint, _sample(1, bengle));
      await pumpEventQueue();
      expect(oldValues.single.pressure, 1);
      final retired = ble.subscribers[endpoint.uuid]!;

      ble.failNextStateWrite = true;
      await machine.requestState(MachineState.idle);
      final currentValues = <MachineSnapshot>[];
      final current = machine.currentSnapshot.listen(currentValues.add);
      addTearDown(current.cancel);
      await pumpEventQueue();
      expect(currentValues, isEmpty);
      retired(_sample(3, bengle));
      await pumpEventQueue();
      expect(currentValues, isEmpty);
      expect(oldValues, hasLength(1));
      ble.emitNotification(endpoint, _sample(2, bengle));
      await pumpEventQueue();
      expect(currentValues.single.pressure, 2);
    },
  );

  test(
    'snapshot bengle=$bengle timeout recovery keeps existing listeners live',
    () async {
      final ble = _RecoveringSnapshotTransport()..queueOnConnectResponses();
      final machine = _SnapshotMachine(transport: ble, bengle: bengle);
      addTearDown(machine.dispose);
      await machine.onConnect();
      final endpoint = bengle ? Endpoint.bengleShotSample : Endpoint.shotSample;
      final values = <MachineSnapshot>[];
      final subscription = machine.currentSnapshot.listen(values.add);
      addTearDown(subscription.cancel);
      final states = <ConnectionState>[];
      final connection = machine.connectionState.listen(states.add);
      addTearDown(connection.cancel);
      await pumpEventQueue();
      ble.emitNotification(endpoint, _sample(1, bengle));
      await pumpEventQueue();

      ble.failNextStateWrite = true;
      await machine.requestState(MachineState.idle);
      ble.emitNotification(endpoint, _sample(2, bengle));
      await pumpEventQueue();

      expect(values.map((snapshot) => snapshot.pressure), [1, 2]);
      expect(states, isNot(contains(ConnectionState.disconnected)));
      expect(ble.disconnectCalls, 1);
      expect(ble.connectCalls, 2);
    },
  );
}

Uint8List _sample(int pressure, bool bengle) => (ByteData(
  bengle ? bengleShotSampleLength : 19,
)..setUint16(2, pressure * (bengle ? 100 : 4096))).buffer.asUint8List();

class _SnapshotMachine extends UnifiedDe1 {
  _SnapshotMachine({required super.transport, required this.bengle});

  final bool bengle;

  @override
  DeviceImplementation get implementation =>
      bengle ? DeviceImplementation.bengle : DeviceImplementation.unifiedDe1;

  @override
  Future<void> onConnect() async {
    await super.onConnect();
    if (bengle) await enableBengleShotSample();
  }
}

void main() {
  _sampleStreamTests();
  for (final bengle in [false, true]) {
    _automaticRecoveryTests(bengle);
    test(
      'snapshot bengle=$bengle reconnect uses only the new session',
      () async {
        final ble = FakeBleTransport()..queueOnConnectResponses();
        final machine = _SnapshotMachine(transport: ble, bengle: bengle);
        addTearDown(machine.dispose);
        await machine.onConnect();
        final oldValues = <MachineSnapshot>[];
        final old = machine.currentSnapshot.listen(oldValues.add);
        await pumpEventQueue();
        final endpoint = bengle
            ? Endpoint.bengleShotSample
            : Endpoint.shotSample;
        Uint8List sample(int pressure) {
          final data = ByteData(bengle ? bengleShotSampleLength : 19)
            ..setUint16(2, pressure * (bengle ? 100 : 4096));
          return data.buffer.asUint8List();
        }

        ble.emitNotification(endpoint, sample(1));
        await pumpEventQueue();
        expect(oldValues.single.pressure, 1);
        ble.emitConnectionState(ConnectionState.disconnected);
        await pumpEventQueue();
        ble.emitConnectionState(ConnectionState.connected);
        ble.queueOnConnectResponses();
        await machine.onConnect();
        final currentValues = <MachineSnapshot>[];
        final current = machine.currentSnapshot.listen(currentValues.add);
        await pumpEventQueue();
        expect(currentValues, isEmpty);
        ble.emitNotification(endpoint, sample(2));
        await pumpEventQueue();
        expect(currentValues.single.pressure, 2);
        expect(oldValues, hasLength(1));
        await old.cancel();
        await current.cancel();
      },
    );
  }
}
