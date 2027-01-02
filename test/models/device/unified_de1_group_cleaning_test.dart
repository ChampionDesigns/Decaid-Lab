import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/group_cleaning.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle_mmr.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/start_refusal.dart';

import '../../helpers/fake_ble_transport.dart';

List<int> _stateRequests(FakeBleTransport transport) => transport.writes
    .where((w) => w.characteristicUUID == Endpoint.requestedState.uuid)
    .map((w) => w.data.single)
    .toList();

Future<Bengle> _connect(FakeBleTransport transport, int? featureCaps) async {
  transport.queueOnConnectResponses(v13Model: 128);
  transport.queuePaletteHydrationResponses();
  if (featureCaps == null) {
    transport.failMmrReadsForAddresses.add(BengleMmr.featureCaps.address);
  } else {
    transport.queueMmrResponseInt(BengleMmr.featureCaps, featureCaps);
  }
  final bengle = Bengle(transport: transport);
  addTearDown(bengle.dispose);
  await bengle.onConnect();
  await transport.completeStepShaperConnectRead();
  transport.writes.clear();
  return bengle;
}

void main() {
  for (final (caps, supported) in [(0x8, true), (0x4, false), (null, false)]) {
    test('feature caps $caps', () async {
      final bengle = await _connect(FakeBleTransport(), caps);
      expect(bengle.groupCleaningSupported, supported);
    });
  }

  test('the support ends with the connection', () async {
    final bengle = await _connect(FakeBleTransport(), 0x8);
    await bengle.onDisconnect();
    expect(bengle.groupCleaningSupported, isFalse);
  });

  for (final (run, request) in [
    (GroupCleaningRun.clean, 0x12),
    (GroupCleaningRun.rinse, 0x1A),
  ]) {
    test('the start of ${run.name} writes only its request', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x8);

      await bengle.startGroupCleaning(run);

      expect(transport.writes, hasLength(1));
      expect(_stateRequests(transport), [request]);
    });

    test('a start of ${run.name} without support sends nothing', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x4);

      await expectLater(
        bengle.startGroupCleaning(run),
        throwsA(isA<GroupCleaningUnsupportedException>()),
      );

      expect(transport.writes, isEmpty);
    });
  }

  for (final (name, bytes, expected) in [
    (
      'the heat',
      [1, 1, 0, 0, 0xFF, 0xFF, 0, 2],
      {
        'run': 1,
        'stage': 1,
        'block': 0,
        'repeat': 0,
        'secondsLeft': null,
        'result': 0,
        'safeToOpen': false,
        'rinseNecessary': true,
      },
    ),
    (
      'a soak',
      [1, 3, 2, 2, 0x2C, 0x01, 0, 2],
      {
        'run': 1,
        'stage': 3,
        'block': 2,
        'repeat': 2,
        'secondsLeft': 300,
        'result': 0,
        'safeToOpen': false,
        'rinseNecessary': true,
      },
    ),
    (
      'a good end',
      [2, 0, 0, 0, 0, 0, 1, 1],
      {
        'run': 2,
        'stage': 0,
        'block': 0,
        'repeat': 0,
        'secondsLeft': 0,
        'result': 1,
        'safeToOpen': true,
        'rinseNecessary': false,
      },
    ),
    (
      'unknown codes',
      [7, 8, 9, 10, 1, 0, 200, 0xFC],
      {
        'run': 7,
        'stage': 8,
        'block': 9,
        'repeat': 10,
        'secondsLeft': 1,
        'result': 200,
        'safeToOpen': false,
        'rinseNecessary': false,
      },
    ),
  ]) {
    test('the status of $name', () async {
      final transport = FakeBleTransport();
      final bengle = await _connect(transport, 0x8);
      transport.queueMmrResponseRaw(BengleMmr.cleanStatus, bytes);

      final status = await bengle.readGroupCleaningStatus();

      expect(status.toJson(), expected);
      expect(transport.writes.single.data.sublist(0, 4), [1, 0x80, 0x3B, 0x34]);
    });
  }

  test('the start refusal is one read of one word, without the cleaning '
      'support', () async {
    final transport = FakeBleTransport();
    final StartRefusalCapability bengle = await _connect(transport, 0x0);
    transport.queueMmrResponseRaw(BengleMmr.startRefused, [3, 0x12, 102, 0]);

    final refusal = await bengle.readStartRefusal();

    expect(refusal.toJson(), {
      'count': 3,
      'requestedState': 0x12,
      'reason': 102,
    });
    expect(transport.writes.single.data.sublist(0, 4), [0, 0x80, 0x3B, 0x30]);
  });
}
