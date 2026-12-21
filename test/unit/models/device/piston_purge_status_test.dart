import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle_mmr.dart';
import 'package:reaprime/src/models/device/piston_purge.dart';

import '../../../helpers/fake_ble_transport.dart';

const _statusAddress = 0x803994;

List<int> _frame(List<int> word, {int address = _statusAddress}) => [
  0,
  (address >> 16) & 0xFF,
  (address >> 8) & 0xFF,
  address & 0xFF,
  ...word,
];

PistonPurgeStatus _decode(List<int> word) => PistonPurgeStatus.decodeFrame(
  _frame(word),
  expectedAddress: _statusAddress,
);

Future<Bengle> _connectWithFeatureCaps(List<int> word) async {
  final transport = FakeBleTransport();
  addTearDown(transport.dispose);
  transport.queueOnConnectResponses(v13Model: 128);
  transport.queuePaletteHydrationResponses();
  transport.queueMmrResponseRaw(BengleMmr.featureCaps, word);
  transport.queueMmrResponseRaw(BengleMmr.pumpPurgeStatus, const [0, 0, 0, 0]);
  final bengle = Bengle(transport: transport);
  addTearDown(bengle.dispose);
  await bengle.onConnect();
  await pumpEventQueue(times: 20);
  return bengle;
}

void main() {
  group('PumpPurgeStatus word layout', () {
    test('byte 0 is the purge-required flag', () {
      expect(_decode([0, 0, 0, 0]).requiredFlag, isFalse);
      expect(_decode([1, 0, 0, 0]).requiredFlag, isTrue);
    });

    test('byte 1 cause keeps its value when the flag is clear', () {
      final status = _decode([0, 1, 0, 0]);
      expect(status.requiredFlag, isFalse);
      expect(status.cause, 1);
    });

    test('bytes 1, 2 and 3 are cause, stage plus one and last result', () {
      expect(_decode([1, 4, 3, 1]).toJson(), {
        'required': true,
        'cause': 4,
        'stage': 3,
        'lastResult': 1,
      });
    });

    test('a word with bit 31 set decodes byte 3 as 255', () {
      final status = _decode([1, 5, 0, 0xFF]);
      expect(status.requiredFlag, isTrue);
      expect(status.cause, 5);
      expect(status.lastResult, 0xFF);
    });

    test('a required flag other than 0 or 1 is a protocol error', () {
      expect(
        () => _decode([2, 0, 0, 0]),
        throwsA(isA<PistonPurgeProtocolException>()),
      );
    });

    test('a reply for another address is a protocol error', () {
      expect(
        () => PistonPurgeStatus.decodeFrame(
          _frame(const [1, 0, 0, 0], address: 0x803970),
          expectedAddress: _statusAddress,
        ),
        throwsA(isA<PistonPurgeProtocolException>()),
      );
    });
  });

  group('FeatureCaps word with bit 31 set', () {
    test('bit 1 still negotiates Piston Purge', () async {
      final bengle = await _connectWithFeatureCaps(const [0x02, 0, 0, 0x80]);
      expect(bengle.pistonPurgeSupported, isTrue);
    });

    test('bit 31 alone does not negotiate Piston Purge', () async {
      final bengle = await _connectWithFeatureCaps(const [0, 0, 0, 0x80]);
      expect(bengle.pistonPurgeSupported, isFalse);
    });
  });
}
