import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/firmware_update_state.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/piston_purge.dart';

import '../../helpers/fake_ble_transport.dart';

int _address(Uint8List data) => data[1] << 16 | data[2] << 8 | data[3];

Iterable<FakeBleWrite> _mmrReads(FakeBleTransport t, MMRItem item) =>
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
    Duration pollInterval = const Duration(seconds: 30),
  }) async {
    final bengle = Bengle(
      transport: transport,
      pistonPurgeStatusPollInterval: pollInterval,
    );
    transport.queueOnConnectResponses(v13Model: 128, featureCaps: featureCaps);
    transport.queuePaletteHydrationResponses();
    if (purgeStatusWords.isNotEmpty) {
      transport.queueMmrResponseIntSequence(
        MMRItem.pumpPurgeStatus,
        purgeStatusWords,
      );
    }
    await bengle.onConnect();
    await transport.completeNativeShapeConnectRead();
    addTearDown(bengle.onDisconnect);
    return bengle;
  }

  group('support check (reg 63 FeatureCaps bit 1)', () {
    test('bit 1 set: supported, reg 29 gets 0x1 | 0x4', () async {
      final bengle = await connectBengle(featureCaps: 0x3);

      expect(_mmrReads(transport, MMRItem.featureCaps), hasLength(1));
      expect(bengle.pistonPurgeSupported, isTrue);
      expect(_flagWrites(transport), [5]);
    });

    test('bit 1 clear: not supported, reg 29 stays 0x1', () async {
      final bengle = await connectBengle(featureCaps: 0x1);

      expect(_mmrReads(transport, MMRItem.featureCaps), hasLength(1));
      expect(bengle.pistonPurgeSupported, isFalse);
      expect(_flagWrites(transport), [1]);
    });

    test('a failed read counts as not supported', () async {
      transport.failMmrReadsForAddresses.add(MMRItem.featureCaps.address);
      final bengle = await connectBengle();

      expect(bengle.pistonPurgeSupported, isFalse);
      expect(_flagWrites(transport), [1]);
    });

    test('no reply counts as not supported', () async {
      final bengle = await connectBengle(featureCaps: null);

      expect(_mmrReads(transport, MMRItem.featureCaps), hasLength(1));
      expect(bengle.pistonPurgeSupported, isFalse);
      expect(_flagWrites(transport), [1]);
    });

    test('a DE1 does not read reg 63 or reg 67 and writes 0x1', () async {
      final de1 = UnifiedDe1(transport: transport);
      transport.queueOnConnectResponses(v13Model: 1, featureCaps: 0x3);
      transport.queueMmrResponseInt(MMRItem.pumpPurgeStatus, _purgeNeeded);
      await de1.onConnect();
      addTearDown(de1.onDisconnect);
      transport.emitNotification(Endpoint.stateInfo, [0x02, 26]);
      await _settle();

      expect(_mmrReads(transport, MMRItem.featureCaps), isEmpty);
      expect(_mmrReads(transport, MMRItem.pumpPurgeStatus), isEmpty);
      expect(_flagWrites(transport), [1]);
      expect(de1.pistonPurgeSupported, isFalse);
    });
  });

  group('status (reg 67 PumpPurgeStatus)', () {
    test('is read and decoded at connect when supported', () async {
      final bengle = await connectBengle(featureCaps: 0x3);

      expect(_mmrReads(transport, MMRItem.pumpPurgeStatus), hasLength(1));
      final status = bengle.latestPistonPurgeStatus!;
      expect(status.purgeRequired, isTrue);
      expect(status.cause, PistonPurgeCause.transport);
      expect(await bengle.pistonPurgeStatus.first, status);
    });

    test('is never read when not supported', () async {
      final bengle = await connectBengle(
        featureCaps: 0x1,
        pollInterval: const Duration(milliseconds: 10),
      );
      transport.emitNotification(Endpoint.stateInfo, [0x02, 26]);
      transport.emitNotification(Endpoint.stateInfo, [0x03, 21]);
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(_mmrReads(transport, MMRItem.pumpPurgeStatus), isEmpty);
      expect(bengle.latestPistonPurgeStatus, isNull);
    });

    test(
      'is read again on each Idle or Busy state change, not in a purge',
      () async {
        final bengle = await connectBengle(
          featureCaps: 0x3,
          purgeStatusWords: [
            _purgeNeeded,
            _purgeNeeded,
            0x00000101,
            0x01000100,
          ],
        );
        expect(_mmrReads(transport, MMRItem.pumpPurgeStatus), hasLength(1));

        transport.emitNotification(Endpoint.stateInfo, [0x02, 26]);
        await _settle();
        expect(_mmrReads(transport, MMRItem.pumpPurgeStatus), hasLength(2));

        transport.emitNotification(Endpoint.stateInfo, [0x02, 26]);
        transport.emitNotification(Endpoint.stateInfo, [0x17, 3]);
        transport.emitNotification(Endpoint.stateInfo, [0x17, 4]);
        await _settle();
        expect(_mmrReads(transport, MMRItem.pumpPurgeStatus), hasLength(2));

        transport.emitNotification(Endpoint.stateInfo, [0x03, 21]);
        await _settle();
        expect(_mmrReads(transport, MMRItem.pumpPurgeStatus), hasLength(3));

        transport.emitNotification(Endpoint.stateInfo, [0x02, 0]);
        await _settle();
        expect(_mmrReads(transport, MMRItem.pumpPurgeStatus), hasLength(4));
        expect(bengle.latestPistonPurgeStatus!.purgeRequired, isFalse);
        expect(
          bengle.latestPistonPurgeStatus!.lastResult,
          PistonPurgeResult.done,
        );
      },
    );

    test('is polled while Idle or Busy and not in another state', () async {
      await connectBengle(
        featureCaps: 0x3,
        purgeStatusWords: List.filled(40, _purgeNeeded),
        pollInterval: const Duration(milliseconds: 20),
      );
      transport.emitNotification(Endpoint.stateInfo, [0x04, 5]);
      await _settle();
      final atEspresso = _mmrReads(transport, MMRItem.pumpPurgeStatus).length;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(_mmrReads(transport, MMRItem.pumpPurgeStatus).length, atEspresso);

      transport.emitNotification(Endpoint.stateInfo, [0x02, 26]);
      await _settle();
      final atIdle = _mmrReads(transport, MMRItem.pumpPurgeStatus).length;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        _mmrReads(transport, MMRItem.pumpPurgeStatus).length,
        greaterThan(atIdle + 1),
      );
    });

    test('is not polled while a firmware upload owns the link', () async {
      await connectBengle(
        featureCaps: 0x3,
        purgeStatusWords: List.filled(40, _purgeNeeded),
        pollInterval: const Duration(milliseconds: 20),
      );
      transport.emitNotification(Endpoint.stateInfo, [0x16, 0]);
      await _settle();
      final atUpload = _mmrReads(transport, MMRItem.pumpPurgeStatus).length;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(_mmrReads(transport, MMRItem.pumpPurgeStatus).length, atUpload);
    });

    test('a state change during a firmware upload starts no read', () async {
      final bengle = await connectBengle(
        featureCaps: 0x3,
        purgeStatusWords: List.filled(10, _purgeNeeded),
      );
      bengle.debugSetFirmwareUpdateState(FirmwareUpdateState.uploading);
      final before = _mmrReads(transport, MMRItem.pumpPurgeStatus).length;
      transport.emitNotification(Endpoint.stateInfo, [0x02, 26]);
      transport.emitNotification(Endpoint.stateInfo, [0x03, 21]);
      await _settle();
      expect(_mmrReads(transport, MMRItem.pumpPurgeStatus).length, before);
    });

    test('stops at disconnect', () async {
      final bengle = await connectBengle(
        featureCaps: 0x3,
        purgeStatusWords: List.filled(40, _purgeNeeded),
        pollInterval: const Duration(milliseconds: 20),
      );
      transport.emitNotification(Endpoint.stateInfo, [0x02, 26]);
      await _settle();
      await bengle.onDisconnect();
      final atDisconnect = _mmrReads(transport, MMRItem.pumpPurgeStatus).length;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        _mmrReads(transport, MMRItem.pumpPurgeStatus).length,
        atDisconnect,
      );
    });

    Future<(Bengle, Future<void>)> connectHoldingFirstRead() async {
      final bengle = Bengle(
        transport: transport,
        pistonPurgeStatusPollInterval: const Duration(milliseconds: 20),
      );
      transport.queueOnConnectResponses(v13Model: 128, featureCaps: 0x3);
      transport.queuePaletteHydrationResponses();
      final connecting = bengle.onConnect();
      for (var i = 0; i < 500; i++) {
        if (_mmrReads(transport, MMRItem.pumpPurgeStatus).isNotEmpty) break;
        await Future<void>.delayed(Duration.zero);
      }
      expect(_mmrReads(transport, MMRItem.pumpPurgeStatus), hasLength(1));
      return (bengle, connecting);
    }

    void answerPurgeRead(int word) {
      final address = MMRItem.pumpPurgeStatus.address;
      final reply = ByteData(20)
        ..setUint8(0, 0x04)
        ..setUint8(1, address >> 16 & 0xFF)
        ..setUint8(2, address >> 8 & 0xFF)
        ..setUint8(3, address & 0xFF)
        ..setInt32(4, word, Endian.little);
      transport.emitNotification(
        Endpoint.readFromMMR,
        reply.buffer.asUint8List(),
      );
    }

    test('a disconnect during the first read leaves no monitor', () async {
      final (bengle, connecting) = await connectHoldingFirstRead();
      await bengle.onDisconnect();
      answerPurgeRead(_purgeNeeded);
      await connecting;
      await transport.completeNativeShapeConnectRead();
      transport.emitNotification(Endpoint.stateInfo, [0x02, 26]);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(bengle.pistonPurgeMonitorRunning, isFalse);
      expect(_mmrReads(transport, MMRItem.pumpPurgeStatus), hasLength(1));
      expect(bengle.latestPistonPurgeStatus, isNull);
    });

    test(
      'a dispose during the first read leaves no monitor (dispose stop)',
      () async {
        final (bengle, connecting) = await connectHoldingFirstRead();
        await bengle.dispose();
        answerPurgeRead(_purgeNeeded);
        await connecting;
        await transport.completeNativeShapeConnectRead();
        transport.emitNotification(Endpoint.stateInfo, [0x02, 26]);
        await Future<void>.delayed(const Duration(milliseconds: 100));

        expect(bengle.pistonPurgeMonitorRunning, isFalse);
        expect(_mmrReads(transport, MMRItem.pumpPurgeStatus), hasLength(1));
        expect(bengle.latestPistonPurgeStatus, isNull);
      },
    );

    test('a stop while a restart stops the old monitor wins', () async {
      final bengle = await connectBengle(
        featureCaps: 0x3,
        purgeStatusWords: List.filled(10, _purgeNeeded),
        pollInterval: const Duration(milliseconds: 20),
      );
      expect(bengle.pistonPurgeMonitorRunning, isTrue);
      // ignore: invalid_use_of_protected_member
      final restarting = bengle.startPistonPurgeMonitor();
      // ignore: invalid_use_of_protected_member
      await bengle.stopPistonPurgeMonitor();
      await restarting;
      final afterStop = _mmrReads(transport, MMRItem.pumpPurgeStatus).length;
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(bengle.pistonPurgeMonitorRunning, isFalse);
      expect(_mmrReads(transport, MMRItem.pumpPurgeStatus).length, afterStop);
    });

    test('a failed read keeps the last status and does not throw', () async {
      final bengle = await connectBengle(featureCaps: 0x3);
      final before = bengle.latestPistonPurgeStatus;
      transport.failMmrReadsForAddresses.add(MMRItem.pumpPurgeStatus.address);
      transport.emitNotification(Endpoint.stateInfo, [0x03, 21]);
      await _settle();

      expect(bengle.latestPistonPurgeStatus, before);
    });
  });

  group('reconnect of the same instance', () {
    test(
      'keeps the support from the first connect and writes no MMR',
      () async {
        final bengle = await connectBengle(featureCaps: 0x3);
        await bengle.onDisconnect();
        transport.queueMmrResponseInt(MMRItem.calFlowEst, 1000);
        transport.queuePaletteHydrationResponses();
        transport.queueMmrResponseInt(MMRItem.pumpPurgeStatus, _purgeNeeded);
        await bengle.onConnect();
        await transport.completeNativeShapeConnectRead();

        expect(_mmrReads(transport, MMRItem.featureCaps), hasLength(1));
        expect(bengle.pistonPurgeSupported, isTrue);
        expect(_flagWrites(transport), [5]);
        expect(bengle.latestPistonPurgeStatus?.purgeRequired, isTrue);
      },
    );

    test('drops the last status when the first read fails', () async {
      final bengle = await connectBengle(featureCaps: 0x3);
      expect(bengle.latestPistonPurgeStatus, isNotNull);
      await bengle.onDisconnect();
      expect(bengle.latestPistonPurgeStatus, isNull);
      transport.failMmrReadsForAddresses.add(MMRItem.pumpPurgeStatus.address);
      transport.queueMmrResponseInt(MMRItem.calFlowEst, 1000);
      transport.queuePaletteHydrationResponses();
      await bengle.onConnect();
      await transport.completeNativeShapeConnectRead();

      expect(bengle.pistonPurgeSupported, isTrue);
      expect(bengle.latestPistonPurgeStatus, isNull);
    });
  });

  group('request 0x17', () {
    test('goes out through the state request path when supported', () async {
      final bengle = await connectBengle(featureCaps: 0x3);
      transport.writes.clear();

      await bengle.requestPistonPurge();

      expect(_requestedStates(transport), [0x17]);
    });

    test('stop is the Idle request 0x02', () async {
      final bengle = await connectBengle(featureCaps: 0x3);
      transport.writes.clear();

      await bengle.requestPistonPurge();
      await bengle.requestState(MachineState.idle);

      expect(_requestedStates(transport), [0x17, 0x02]);
    });

    test('is refused and sends nothing when not supported', () async {
      final bengle = await connectBengle(featureCaps: 0x1);
      transport.writes.clear();

      await expectLater(
        bengle.requestPistonPurge(),
        throwsA(isA<PistonPurgeUnsupportedException>()),
      );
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
    expect(snapshots.last.state.substate, MachineSubstate.pistonPurgeWalkM1);
  });

  test('a stream subscriber gets each new status', () async {
    final bengle = await connectBengle(
      featureCaps: 0x3,
      purgeStatusWords: [_purgeNeeded, 0x01000100],
    );
    final seen = <PistonPurgeStatus?>[];
    final sub = bengle.pistonPurgeStatus.listen(seen.add);
    addTearDown(sub.cancel);
    transport.emitNotification(Endpoint.stateInfo, [0x02, 0]);
    await _settle();
    expect(seen.map((s) => s?.purgeRequired), [true, false]);
  });
}
