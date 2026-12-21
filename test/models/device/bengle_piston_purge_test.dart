import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle_mmr.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/mmr_address.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/piston_purge.dart';

import '../../helpers/fake_ble_transport.dart';

int _address(Uint8List data) => data[1] << 16 | data[2] << 8 | data[3];

Iterable<FakeBleWrite> _mmrReads(FakeBleTransport t, MmrAddress item) =>
    t.writes.where(
      (w) =>
          w.characteristicUUID == Endpoint.readFromMMR.uuid &&
          w.data.length >= 4 &&
          _address(w.data) == item.address & 0xFFFFFF,
    );

List<int> _flagWrites(FakeBleTransport t) => t.writes
    .where(
      (w) =>
          w.characteristicUUID == Endpoint.writeToMMR.uuid &&
          w.data.length >= 8 &&
          _address(w.data) == MMRItem.appFeatureFlags.address & 0xFFFFFF,
    )
    .map((w) => ByteData.sublistView(w.data, 4, 8).getUint32(0, Endian.little))
    .toList();

List<int> _requestedStates(FakeBleTransport t) => t.writes
    .where((w) => w.characteristicUUID == Endpoint.requestedState.uuid)
    .map((w) => w.data.first)
    .toList();

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

const _purgeNeeded = 0x00000101;

void main() {
  late FakeBleTransport transport;

  setUp(() {
    transport = FakeBleTransport();
  });

  tearDown(() => transport.dispose());

  Future<Bengle> connectBengle({
    int? featureCaps,
    List<int> purgeStatusWords = const [_purgeNeeded],
  }) async {
    final bengle = Bengle(transport: transport);
    transport.queueOnConnectResponses(v13Model: 128, featureCaps: featureCaps);
    transport.queuePaletteHydrationResponses();
    if (purgeStatusWords.isNotEmpty) {
      transport.queueMmrResponseIntSequence(
        BengleMmr.pumpPurgeStatus,
        purgeStatusWords,
      );
    }
    await bengle.onConnect();
    await transport.completeStepShaperConnectRead();
    addTearDown(bengle.onDisconnect);
    await _settle();
    return bengle;
  }

  group('support check (reg 63 FeatureCaps bit 1)', () {
    test('bit 1 set: supported, reg 29 gets 0x1 | 0x4', () async {
      final bengle = await connectBengle(featureCaps: 0x3);

      expect(_mmrReads(transport, BengleMmr.featureCaps), hasLength(1));
      expect(bengle.pistonPurgeSupported, isTrue);
      expect(_flagWrites(transport), [5]);
    });

    test('bit 1 clear: not supported, reg 29 stays 0x1', () async {
      final bengle = await connectBengle(featureCaps: 0x1);

      expect(_mmrReads(transport, BengleMmr.featureCaps), hasLength(1));
      expect(bengle.pistonPurgeSupported, isFalse);
      expect(_flagWrites(transport), [1]);
    });

    test('a failed read counts as not supported', () async {
      transport.failMmrReadsForAddresses.add(BengleMmr.featureCaps.address);
      final bengle = await connectBengle();

      expect(bengle.pistonPurgeSupported, isFalse);
      expect(_flagWrites(transport), [1]);
    });

    test('no reply counts as not supported', () async {
      final bengle = await connectBengle(featureCaps: null);

      expect(_mmrReads(transport, BengleMmr.featureCaps), hasLength(1));
      expect(bengle.pistonPurgeSupported, isFalse);
      expect(_flagWrites(transport), [1]);
    });

    test('a DE1 does not read reg 63 or reg 67 and writes 0x1', () async {
      final de1 = UnifiedDe1(transport: transport);
      transport.queueOnConnectResponses(v13Model: 1, featureCaps: 0x3);
      transport.queueMmrResponseInt(BengleMmr.pumpPurgeStatus, _purgeNeeded);
      await de1.onConnect();
      addTearDown(de1.onDisconnect);
      transport.emitNotification(Endpoint.stateInfo, [0x02, 26]);
      await _settle();

      expect(_mmrReads(transport, BengleMmr.featureCaps), isEmpty);
      expect(_mmrReads(transport, BengleMmr.pumpPurgeStatus), isEmpty);
      expect(_flagWrites(transport), [1]);
      expect(de1, isNot(isA<PistonPurgeCapability>()));
    });
  });

  group('status (reg 67 PumpPurgeStatus)', () {
    test('is read at connect when supported', () async {
      final bengle = await connectBengle(featureCaps: 0x3);

      expect(_mmrReads(transport, BengleMmr.pumpPurgeStatus), hasLength(1));
      expect(bengle.pistonPurgeSupported, isTrue);
    });

    test('is never read when not supported', () async {
      final bengle = await connectBengle(featureCaps: 0x1);
      transport.emitNotification(Endpoint.stateInfo, [0x02, 26]);
      transport.emitNotification(Endpoint.stateInfo, [0x03, 21]);
      await _settle();

      expect(_mmrReads(transport, BengleMmr.pumpPurgeStatus), isEmpty);
      await expectLater(
        bengle.readPistonPurgeStatus(),
        throwsA(isA<PistonPurgeUnsupportedException>()),
      );
    });
  });

  group('request 0x17', () {
    test('goes out through the state request path when supported', () async {
      final bengle = await connectBengle(featureCaps: 0x3);
      transport.emitNotification(Endpoint.stateInfo, [0x02, 0]);
      await _settle();
      transport.writes.clear();

      await bengle.requestState(MachineState.pistonPurge);

      expect(_requestedStates(transport), [0x17]);
    });

    test('stop is the Idle request 0x02', () async {
      final bengle = await connectBengle(featureCaps: 0x3);
      transport.emitNotification(Endpoint.stateInfo, [0x02, 0]);
      await _settle();
      transport.writes.clear();

      await bengle.requestState(MachineState.pistonPurge);
      await bengle.requestState(MachineState.idle);

      expect(_requestedStates(transport), [0x17, 0x02]);
    });

    test('is refused and sends nothing when not supported', () async {
      final bengle = await connectBengle(featureCaps: 0x1);
      transport.writes.clear();

      await expectLater(
        bengle.requestState(MachineState.pistonPurge),
        throwsA(isA<PistonPurgeUnsupportedException>()),
      );
      expect(_requestedStates(transport), isEmpty);
    });

    test('is refused and sends nothing on a DE1', () async {
      final de1 = UnifiedDe1(transport: transport);
      transport.queueOnConnectResponses(v13Model: 1);
      await de1.onConnect();
      addTearDown(de1.onDisconnect);
      transport.writes.clear();

      await expectLater(
        de1.requestState(MachineState.pistonPurge),
        throwsA(isA<PistonPurgeUnsupportedException>()),
      );
      expect(_requestedStates(transport), isEmpty);
    });
  });

  test('the snapshot decodes state 0x17 substates by the state', () async {
    final bengle = await connectBengle(featureCaps: 0x3);
    final snapshots = <MachineSnapshot>[];
    final sub = bengle.currentSnapshot.listen(snapshots.add);
    addTearDown(sub.cancel);

    transport.emitNotification(Endpoint.stateInfo, [0x17, 7]);
    transport.emitNotification(Endpoint.bengleShotSample, List.filled(28, 0));
    await _settle();

    expect(snapshots.last.state.state, MachineState.pistonPurge);
    expect(snapshots.last.state.substate, MachineSubstate.purgeWalkM1);
  });
}
