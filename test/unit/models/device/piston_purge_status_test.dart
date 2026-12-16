import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/piston_purge.dart';

int _word({int flag = 0, int cause = 0, int stage = 0, int result = 0}) =>
    flag | (cause << 8) | (stage << 16) | (result << 24);

void main() {
  group('PistonPurgeStatus.fromWord', () {
    test('byte 0 is the purge-required flag', () {
      expect(PistonPurgeStatus.fromWord(_word()).purgeRequired, isFalse);
      expect(PistonPurgeStatus.fromWord(_word(flag: 1)).purgeRequired, isTrue);
    });

    test('byte 1 cause keeps its value when the flag is clear', () {
      final status = PistonPurgeStatus.fromWord(_word(cause: 1));
      expect(status.purgeRequired, isFalse);
      expect(status.cause, PistonPurgeCause.transport);
      expect(status.causeCode, 1);
    });

    const causes = <int, PistonPurgeCause>{
      0: PistonPurgeCause.none,
      1: PistonPurgeCause.transport,
      2: PistonPurgeCause.reserved,
      3: PistonPurgeCause.reserved,
      4: PistonPurgeCause.service,
      5: PistonPurgeCause.readError,
    };
    for (final entry in causes.entries) {
      test('cause ${entry.key} decodes to ${entry.value.name}', () {
        final status = PistonPurgeStatus.fromWord(
          _word(flag: 1, cause: entry.key),
        );
        expect(status.cause, entry.value);
        expect(status.toJson()['cause'], entry.value.name);
        expect(status.toJson()['causeCode'], entry.key);
      });
    }

    test('an unknown cause decodes to a named unknown value', () {
      final status = PistonPurgeStatus.fromWord(_word(flag: 1, cause: 9));
      expect(status.cause, PistonPurgeCause.unknown);
      expect(status.toJson()['cause'], 'unknown (9)');
      expect(status.toJson()['causeCode'], 9);
    });

    test('byte 2 stage 0 means no purge runs', () {
      final status = PistonPurgeStatus.fromWord(_word());
      expect(status.stage, isNull);
      expect(status.toJson()['stage'], isNull);
      expect(status.toJson()['stageCode'], 0);
    });

    for (final stage in PistonPurgeStage.values) {
      test('stage code ${stage.substate} decodes to ${stage.name}', () {
        final status = PistonPurgeStatus.fromWord(_word(stage: stage.substate));
        expect(status.stage, stage);
        expect(status.toJson()['stage'], stage.name);
        expect(status.toJson()['stageCode'], stage.substate);
      });
    }

    test('stage substates are the stage enum plus one, 1 to 14', () {
      expect(
        PistonPurgeStage.values.map((s) => s.substate),
        List<int>.generate(14, (i) => i + 1),
      );
      expect(PistonPurgeStage.values.map((s) => s.name), [
        'check',
        'open',
        'fill',
        'fast',
        'bottom',
        'retractM1',
        'walkM1',
        'seatM1',
        'retractM2',
        'walkM2',
        'seatM2',
        'retractSlow',
        'flush',
        'done',
      ]);
    });

    test('an unknown stage code decodes to a named unknown value', () {
      final status = PistonPurgeStatus.fromWord(_word(stage: 15));
      expect(status.stage, isNull);
      expect(status.toJson()['stage'], 'unknown (15)');
      expect(status.toJson()['stageCode'], 15);
    });

    const results = <int, PistonPurgeResult>{
      0: PistonPurgeResult.none,
      1: PistonPurgeResult.done,
      2: PistonPurgeResult.timeLimit,
      3: PistonPurgeResult.stopped,
      4: PistonPurgeResult.interrupted,
      5: PistonPurgeResult.needsSetup,
      6: PistonPurgeResult.notReady,
      7: PistonPurgeResult.oldFirmware,
      8: PistonPurgeResult.stepFailed,
      9: PistonPurgeResult.overPressure,
      10: PistonPurgeResult.outletBlocked,
      11: PistonPurgeResult.sensorFault,
      12: PistonPurgeResult.lowWater,
      13: PistonPurgeResult.pumpFault,
    };
    for (final entry in results.entries) {
      test('result ${entry.key} decodes to ${entry.value.name}', () {
        final status = PistonPurgeStatus.fromWord(_word(result: entry.key));
        expect(status.lastResult, entry.value);
        expect(status.toJson()['lastResult'], entry.value.name);
        expect(status.toJson()['lastResultCode'], entry.key);
      });
    }

    test('an unknown result decodes to a named unknown value', () {
      final status = PistonPurgeStatus.fromWord(_word(result: 14));
      expect(status.lastResult, PistonPurgeResult.unknown);
      expect(status.toJson()['lastResult'], 'unknown (14)');
      expect(status.toJson()['lastResultCode'], 14);
    });

    test('a negative signed word from the MMR unpack decodes byte 3', () {
      final signed = _word(flag: 1, cause: 5, result: 0xFF).toSigned(32);
      expect(signed, isNegative);
      final status = PistonPurgeStatus.fromWord(signed);
      expect(status.purgeRequired, isTrue);
      expect(status.cause, PistonPurgeCause.readError);
      expect(status.lastResultCode, 0xFF);
      expect(status.toJson()['lastResult'], 'unknown (255)');
      expect(status.raw, 0xFF000501);
    });

    test('toJson holds every field the API documents', () {
      final status = PistonPurgeStatus.fromWord(
        _word(flag: 1, cause: 4, stage: 3, result: 1),
      );
      expect(status.toJson(), {
        'purgeRequired': true,
        'cause': 'service',
        'causeCode': 4,
        'stage': 'fill',
        'stageCode': 3,
        'lastResult': 'done',
        'lastResultCode': 1,
        'raw': 0x01030401,
      });
    });
  });
}
