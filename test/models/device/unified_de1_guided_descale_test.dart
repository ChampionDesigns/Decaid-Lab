import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/guided_descale.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle_mmr.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/bengle_shot_sample.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/impl/mock_de1/mock_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/errors.dart';

import '../../helpers/fake_ble_transport.dart';
import '../../helpers/recovering_firmware_transport.dart';

const _descaleRows = [0x00803AF0, 0x00803B00, 0x00803B10, 0x00803B20];

const _status = [
  3, 2, 17, 0x01, 0x09, 0, 178, 255, //
  0xFF, 0xFF, 0x38, 0x04, 0x38, 0x04, 160, 0,
];

class _TwoFrameTransport extends FakeBleTransport {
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
    if (characteristicUUID != Endpoint.readFromMMR.uuid ||
        _address(data) != BengleMmr.descaleRecord.address) {
      return;
    }
    final tail = Uint8List(20)
      ..setAll(0, [7, 0x80, 0x3B, 0x20])
      ..setAll(4, List.generate(16, (i) => i));
    scheduleMicrotask(() => emitNotification(Endpoint.readFromMMR, tail));
  }
}

int _address(Uint8List data) => (data[1] << 16) | (data[2] << 8) | data[3];

List<int> _flagWords(FakeBleTransport transport) => transport.writes
    .where(
      (w) =>
          w.characteristicUUID == Endpoint.writeToMMR.uuid &&
          _address(w.data) == MMRItem.appFeatureFlags.address,
    )
    .map((w) => ByteData.sublistView(w.data).getUint32(4, Endian.little))
    .toList();

List<int> _stateRequests(FakeBleTransport transport) => transport.writes
    .where((w) => w.characteristicUUID == Endpoint.requestedState.uuid)
    .map((w) => w.data.single)
    .toList();

Iterable<FakeBleWrite> _descaleTraffic(FakeBleTransport transport) =>
    transport.writes.where(
      (w) =>
          (w.characteristicUUID == Endpoint.readFromMMR.uuid ||
              w.characteristicUUID == Endpoint.writeToMMR.uuid) &&
          _descaleRows.contains(_address(w.data)),
    );

Future<void> _emitState(
  FakeBleTransport transport,
  De1StateEnum state, [
  int substate = 0,
]) async {
  transport.emitNotification(Endpoint.stateInfo, [state.hexValue, substate]);
  await pumpEventQueue();
}

Future<void> _requestDescaling(
  UnifiedDe1 machine,
  FakeBleTransport transport,
  Endpoint sampleEndpoint,
) async {
  final request = machine.requestState(MachineState.descaling);
  await pumpEventQueue();
  transport.emitNotification(
    sampleEndpoint,
    List.filled(bengleShotSampleLength, 0x5D),
  );
  await request;
}

void _queueConnect(FakeBleTransport transport, int? featureCaps) {
  transport.queueOnConnectResponses(v13Model: 128);
  transport.queuePaletteHydrationResponses();
  if (featureCaps == null) {
    transport.failMmrReadsForAddresses.add(BengleMmr.featureCaps.address);
  } else {
    transport.queueMmrResponseInt(BengleMmr.featureCaps, featureCaps);
    if ((featureCaps & 0x02) != 0) {
      transport.queueMmrResponseRaw(BengleMmr.pumpPurgeStatus, [0, 0, 0, 0]);
    }
  }
}

Future<Bengle> _connect(FakeBleTransport transport, int? featureCaps) async {
  _queueConnect(transport, featureCaps);
  final bengle = Bengle(transport: transport);
  addTearDown(bengle.dispose);
  await bengle.onConnect();
  await transport.completeStepShaperConnectRead();
  await _emitState(transport, De1StateEnum.idle);
  return bengle;
}

Future<void> _start(Bengle bengle, GuidedDescalePhase phase) =>
    bengle.dispatchGuidedDescaleStart(bengle.beginGuidedDescaleStart(phase));

void main() {
  group('support', () {
    for (final (caps, word, supported) in [
      (0x2, 0x5, false),
      (0x4, 0x9, true),
      (0x6, 0xD, true),
      (0x0, 0x1, false),
      (null, 0x1, false),
    ]) {
      test('feature caps $caps', () async {
        final transport = FakeBleTransport();
        final bengle = await _connect(transport, caps);

        expect(_flagWords(transport), isNotEmpty);
        expect(_flagWords(transport), everyElement(word));
        expect(bengle.guidedDescaleSupported, supported);
        expect(bengle.pistonPurgeSupported, caps != null && caps & 0x2 != 0);
        if (supported) return;

        for (final call in <FutureOr<Object?> Function()>[
          bengle.readGuidedDescaleStatus,
          bengle.readGuidedDescaleRecord,
          () => bengle.sendGuidedDescaleCommand(action: 1, promptNumber: 1),
          () => bengle.beginGuidedDescaleStart(GuidedDescalePhase.cooldown),
        ]) {
          await expectLater(
            () async => await call(),
            throwsA(isA<GuidedDescaleUnsupportedException>()),
          );
        }
        expect(_descaleTraffic(transport), isEmpty);

        await _requestDescaling(bengle, transport, Endpoint.bengleShotSample);
        expect(_stateRequests(transport), [0x0A]);
      });
    }

    test('the presence write keeps the guided descale flag', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x4);
      transport.writes.clear();

      await bengle.enableUserPresenceFeature();

      expect(_flagWords(transport), [0x9]);
    });

    test('the flag goes out again after a reconnect', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x4);
      transport.writes.clear();
      _queueConnect(transport, 0x4);

      await bengle.onConnect();

      expect(_flagWords(transport), [0x9]);
      expect(bengle.guidedDescaleSupported, isTrue);
    });

    test('a reconnect without the bit ends the support', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x4);
      transport.writes.clear();
      _queueConnect(transport, null);

      await bengle.onConnect();

      expect(_flagWords(transport), isEmpty);
      expect(bengle.guidedDescaleSupported, isFalse);
      expect(bengle.guidedDescaleReported, isFalse);
    });

    for (final failures in [0, 1, 2]) {
      test('a transport recovery with $failures failed reads', () async {
        final transport = _CapsFailureTransport();
        transport.firmwareWords[MMRItem.v13Model.address] = 128;
        transport.firmwareWords[BengleMmr.featureCaps.address] = 0x4;
        transport.machineRawCalFlowEst = 1000;
        final bengle = await _connect(transport, 0x4);
        transport.writes.clear();
        transport.capsReads = 0;
        transport.capsFailures = failures;
        transport.timeoutNextMmrWrite();

        await bengle.setFanThreshhold(30);
        for (var turn = 0; turn < 1000; turn++) {
          if (transport.capsReads > failures || transport.capsReads == 2) break;
          await pumpEventQueue(times: 1);
        }
        await pumpEventQueue(times: 100);

        expect(transport.reconnectAttempts, 1);
        expect(transport.capsReads, failures == 0 ? 1 : 2);
        expect(bengle.guidedDescaleReported, isTrue);
        expect(bengle.guidedDescaleSupported, failures < 2);
        expect(_flagWords(transport), failures < 2 ? contains(0x9) : isEmpty);
        if (failures == 2) {
          await expectLater(
            bengle.readGuidedDescaleStatus(),
            throwsA(isA<GuidedDescaleUnsupportedException>()),
          );
        }
      });
    }
  });

  group('rows', () {
    test('the status is one read of four words', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x4);
      transport.queueMmrResponseRaw(BengleMmr.descaleStatus, _status);

      final status = await bengle.readGuidedDescaleStatus();

      expect(status.promptNumber, 17);
      expect(status.lastFlow, 8.0);
      final read = _descaleTraffic(transport).single;
      expect(read.data.sublist(0, 4), [3, 0x80, 0x3A, 0xF0]);
    });

    test('the record is one read with two replies', () async {
      final transport = _TwoFrameTransport();
      final bengle = await _connect(transport, 0x4);
      transport.queueMmrResponseRaw(BengleMmr.descaleRecord, [
        1, 1, 0x11, 9, 0, 0, 24, 0, //
        0x58, 0x02, 40, 0, 20, 0, 0x2C, 0x01,
      ]);

      final record = await bengle.readGuidedDescaleRecord();

      expect(record.acidVolume?.returnPath, 300);
      expect(record.rinseVolume?.steam, 0x0100);
      expect(record.message, 14);
      expect(record.sessionCount, 15);
      final read = _descaleTraffic(transport).single;
      expect(read.data.sublist(0, 4), [7, 0x80, 0x3B, 0x10]);
    });

    test('a record without its second reply is a failed read', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x4);
      transport.queueMmrResponseRaw(
        BengleMmr.descaleRecord,
        List.filled(16, 1),
      );

      await expectLater(
        bengle.readGuidedDescaleRecord(),
        throwsA(isA<MmrTimeoutException>()),
      );
    });

    test('a command writes the action and the prompt number', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x4);

      await bengle.sendGuidedDescaleCommand(action: 2, promptNumber: 17);

      final write = _descaleTraffic(transport).single;
      expect(write.characteristicUUID, Endpoint.writeToMMR.uuid);
      expect(write.data.sublist(0, 8), [4, 0x80, 0x3B, 0x00, 2, 17, 0, 0]);
    });
  });

  group('start', () {
    for (final (phase, request) in [
      (GuidedDescalePhase.cooldown, 0x18),
      (GuidedDescalePhase.acid, 0x0A),
      (GuidedDescalePhase.rinse, 0x19),
    ]) {
      test('${phase.name} writes the flag word and then the state', () async {
        final transport = FakeBleTransport();
        final bengle = await _connect(transport, 0x6);
        transport.writes.clear();

        await _start(bengle, phase);

        expect(transport.writes.map((w) => w.characteristicUUID), [
          Endpoint.writeToMMR.uuid,
          Endpoint.requestedState.uuid,
        ]);
        expect(_flagWords(transport), [0xD]);
        expect(_stateRequests(transport), [request]);
      });

      test('${phase.name} sends no request after a failed flag', () async {
        final transport = FakeBleTransport();
        final bengle = await _connect(transport, 0x4);
        transport.failMmrWritesForAddresses.add(
          MMRItem.appFeatureFlags.address,
        );

        await expectLater(_start(bengle, phase), throwsStateError);

        expect(_stateRequests(transport), isEmpty);
        transport.failMmrWritesForAddresses.clear();
        await _start(bengle, phase);
        expect(_stateRequests(transport), [request]);
      });

      for (final (state, permitted) in [
        (De1StateEnum.idle, true),
        (De1StateEnum.refill, phase != GuidedDescalePhase.cooldown),
        (De1StateEnum.busy, phase == GuidedDescalePhase.rinse),
        (De1StateEnum.espresso, false),
      ]) {
        test('${phase.name} in ${state.name}', () async {
          final transport = FakeBleTransport();
          final bengle = await _connect(transport, 0x4);
          await _emitState(transport, state);

          if (permitted) {
            await _start(bengle, phase);
            expect(_stateRequests(transport), [request]);
          } else {
            expect(
              () => bengle.beginGuidedDescaleStart(phase),
              throwsA(isA<GuidedDescaleStateConflictException>()),
            );
            expect(_stateRequests(transport), isEmpty);
          }
        });
      }
    }

    test('refuses a second start while one waits', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x4);
      final ticket = bengle.beginGuidedDescaleStart(GuidedDescalePhase.acid);

      expect(
        () => bengle.beginGuidedDescaleStart(GuidedDescalePhase.acid),
        throwsA(isA<GuidedDescaleStartPendingException>()),
      );

      ticket.cancel();
      await _start(bengle, GuidedDescalePhase.acid);
      expect(_stateRequests(transport), [0x0A]);
    });

    test('a request for idle cancels a start that waits', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x4);
      final ticket = bengle.beginGuidedDescaleStart(GuidedDescalePhase.acid);

      await bengle.requestState(MachineState.idle);

      await expectLater(
        bengle.dispatchGuidedDescaleStart(ticket),
        throwsA(isA<GuidedDescaleStartCancelledException>()),
      );
      expect(_stateRequests(transport), [0x02]);
    });
  });

  group('state requests outside a start', () {
    test('a machine with support refuses the three states', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x4);
      for (final state in [
        MachineState.descaling,
        MachineState.cooldown,
        MachineState.waterPathRinse,
      ]) {
        await expectLater(
          bengle.requestState(state),
          throwsA(isA<GuidedDescaleRequiredException>()),
        );
      }
      expect(_stateRequests(transport), isEmpty);
    });

    test('a machine without support refuses the two new states', () async {
      final transport = FakeBleTransport();
      final machines = [await _connect(transport, 0x2), MockDe1()];
      for (final machine in machines) {
        for (final state in guidedDescaleOnlyStates) {
          await expectLater(
            machine.requestState(state),
            throwsA(isA<GuidedDescaleUnsupportedException>()),
          );
        }
      }
      expect(_stateRequests(transport), isEmpty);
    });

    test('a DE1 has no guided descale and sends the old request', () async {
      final transport = FakeBleTransport();
      transport.queueOnConnectResponses(v13Model: 1);
      final de1 = UnifiedDe1(transport: transport);
      addTearDown(de1.dispose);
      await de1.onConnect();

      expect(de1, isNot(isA<GuidedDescaleCapability>()));
      expect(_flagWords(transport), everyElement(0x1));
      await _emitState(transport, De1StateEnum.idle);
      await _requestDescaling(de1, transport, Endpoint.shotSample);
      expect(_stateRequests(transport), contains(0x0A));
      expect(_descaleTraffic(transport), isEmpty);
    });
  });

  group('lost app flag', () {
    test('each change to substate 0 writes the flag word one time', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x4);
      for (final state in [
        De1StateEnum.descale,
        De1StateEnum.cooldown,
        De1StateEnum.waterPathRinse,
      ]) {
        await _emitState(transport, state, 3);
        transport.writes.clear();

        await _emitState(transport, state);
        await _emitState(transport, state);
        expect(_flagWords(transport), [0x9], reason: state.name);

        await _emitState(transport, state, 4);
        await _emitState(transport, state);
        expect(_flagWords(transport), [0x9, 0x9], reason: state.name);
      }
      expect(bengle.latestMachineState, MachineState.waterPathRinse);
    });

    test('substate 0 writes nothing without support', () async {
      final transport = FakeBleTransport();
      await _connect(transport, 0x2);
      transport.writes.clear();

      await _emitState(transport, De1StateEnum.descale);

      expect(_flagWords(transport), isEmpty);
    });
  });
}

class _CapsFailureTransport extends RecoveringFirmwareTransport {
  int capsReads = 0;
  int capsFailures = 0;

  @override
  Future<void> write(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    bool withResponse = true,
    Duration? timeout,
  }) async {
    if (characteristicUUID == Endpoint.readFromMMR.uuid &&
        data[2] == 0x39 &&
        data[3] == 0x70) {
      capsReads++;
      if (capsReads <= capsFailures) throw StateError('simulated read failure');
    }
    return super.write(
      serviceUUID,
      characteristicUUID,
      data,
      withResponse: withResponse,
      timeout: timeout,
    );
  }
}
