import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/guided_descale.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.utils.dart';
import 'package:reaprime/src/models/device/machine.dart';

const _status = [
  3, 2, 17, 0x01, 0x09, 0, 178, 255, //
  0xFF, 0xFF, 0x38, 0x04, 0x38, 0x04, 160, 0,
];

const _record = [
  1, 1, 0x11, 9, 0, 0, 24, 0, //
  0x58, 0x02, 40, 0, 20, 0, 0x2C, 0x01,
  0x59, 0x02, 41, 0, 21, 0, 0x2D, 0x01,
  0x38, 0x04, 0x1A, 0x04, 160, 162, 1, 3,
];

List<int> _with(List<int> bytes, Map<int, int> changes) => [
  for (var i = 0; i < bytes.length; i++) changes[i] ?? bytes[i],
];

void main() {
  group('GuidedDescaleStatus', () {
    test('decodes the full example', () {
      expect(GuidedDescaleStatus.decode(_status).toJson(), {
        'step': 3,
        'prompt': 2,
        'promptNumber': 17,
        'passes': 0,
        'acidFlag': true,
        'exposure': 0,
        'heatersLocked': true,
        'recommendedLevel': 0,
        'cause': 0,
        'minutesLeft': 178,
        'progress': null,
        'flowReference': null,
        'flowFirst': 1080,
        'flowLast': 1080,
        'lastFlow': 8.0,
        'plannedPause': false,
        'plannedPauseSeconds': null,
        'tankCheck': null,
      });
    });

    for (final (byte, pause, seconds) in [
      (0, false, null),
      (1, true, 5),
      (120, true, 600),
      (254, true, 1270),
      (255, true, null),
    ]) {
      test('decodes the planned pause byte $byte', () {
        final status = GuidedDescaleStatus.decode(
          _with(_status, {1: 0, 2: 0, 15: byte}),
        );
        expect(status.plannedPause, pause);
        expect(status.plannedPauseSeconds, seconds);
        final json = status.toJson();
        expect(json['plannedPause'], pause);
        expect(json, containsPair('plannedPauseSeconds', seconds));
        expect(json, containsPair('tankCheck', null));
      });
    }

    for (final (prompt, byte, tankCheck) in [
      (4, 0, null),
      (4, 1, 1),
      (4, 6, 6),
      (2, 2, 2),
      (5, 5, 5),
      (8, 3, 3),
      (1, 3, null),
    ]) {
      test('decodes byte 15 = $byte at prompt $prompt without a pause', () {
        final json = GuidedDescaleStatus.decode(
          _with(_status, {1: prompt, 15: byte}),
        ).toJson();
        expect(json, containsPair('tankCheck', tankCheck));
        expect(json['plannedPause'], isFalse);
        expect(json, containsPair('plannedPauseSeconds', null));
      });
    }

    test('decodes the packed bits of bytes 3 and 4', () {
      final status = GuidedDescaleStatus.decode(
        _with(_status, {3: 0xF2, 4: 0x34}),
      );
      expect(status.passes, 15);
      expect(status.acidFlag, isFalse);
      expect(status.exposure, 2);
      expect(status.heatersLocked, isFalse);
      expect(status.recommendedLevel, 3);
    });

    test('decodes each absent value as null', () {
      final absent = GuidedDescaleStatus.decode(
        _with(_status, {for (var i = 6; i <= 14; i++) i: 0xFF}),
      );
      expect(absent.minutesLeft, isNull);
      expect(absent.progress, isNull);
      expect(absent.flowReference, isNull);
      expect(absent.flowFirst, isNull);
      expect(absent.flowLast, isNull);
      expect(absent.lastFlow, isNull);
      final present = GuidedDescaleStatus.decode(
        _with(_status, {7: 40, 8: 1, 9: 2}),
      );
      expect(present.progress, 40);
      expect(present.flowReference, 513);
    });

    test('permits an automatic request only without a step and acid', () {
      GuidedDescaleStatus at(int step, int locks) =>
          GuidedDescaleStatus.decode(_with(_status, {0: step, 4: locks}));
      expect(at(0, 0).permitsAutomaticStateRequest, isTrue);
      expect(at(2, 0).permitsAutomaticStateRequest, isFalse);
      expect(at(0, 1).permitsAutomaticStateRequest, isFalse);
    });

    test('refuses a payload of the wrong length', () {
      expect(
        () => GuidedDescaleStatus.decode(_status.sublist(1)),
        throwsA(isA<GuidedDescaleProtocolException>()),
      );
    });
  });

  group('GuidedDescaleRecord', () {
    test('decodes the full example', () {
      expect(GuidedDescaleRecord.decode(_record).toJson(), {
        'result': 1,
        'passes': 1,
        'step': 9,
        'cause': 0,
        'exposure': 0,
        'acidMinutes': 24,
        'acidVolume': {'steam': 600, 'group': 40, 'spigot': 20, 'return': 300},
        'rinseVolume': {'steam': 601, 'group': 41, 'spigot': 21, 'return': 301},
        'restrictionBefore': 1080,
        'restrictionAfter': 1050,
        'flowBefore': 8.0,
        'flowAfter': 8.1,
        'message': 1,
        'sessionCount': 3,
      });
    });

    test('decodes each absent value as null', () {
      final record = GuidedDescaleRecord.decode(
        _with(_record, {
          for (final i in [6, 7, 24, 25, 26, 27, 28, 29]) i: 0xFF,
        }),
      );
      expect(record.acidMinutes, isNull);
      expect(record.restrictionBefore, isNull);
      expect(record.restrictionAfter, isNull);
      expect(record.flowBefore, isNull);
      expect(record.flowAfter, isNull);
    });

    test('format 0 gives result 0 and null for all other values', () {
      final json = GuidedDescaleRecord.decode(_with(_record, {0: 0})).toJson();
      expect(json.remove('result'), 0);
      expect(json, hasLength(13));
      expect(json.values, everyElement(isNull));
    });

    test('refuses an unknown format', () {
      expect(
        () => GuidedDescaleRecord.decode(_with(_record, {0: 2})),
        throwsA(isA<GuidedDescaleProtocolException>()),
      );
    });
  });

  group('state and substate decode', () {
    MachineStateSnapshot decode(
      De1StateEnum state,
      int substate, {
      bool guidedDescale = true,
    }) => mapDe1StateInfoToMachineStateSnapshot(
      stateByte: state.hexValue,
      substateByte: substate,
      bengle: true,
      guidedDescale: guidedDescale,
    );

    const states = {
      De1StateEnum.descale: MachineState.descaling,
      De1StateEnum.cooldown: MachineState.cooldown,
      De1StateEnum.waterPathRinse: MachineState.waterPathRinse,
    };
    const steps = [
      MachineSubstate.descalePrecheck,
      MachineSubstate.descaleCool,
      MachineSubstate.descaleAcidIn,
      MachineSubstate.descaleAcidCharge,
      MachineSubstate.descaleAcidPass,
      MachineSubstate.descaleWaterIn,
      MachineSubstate.descaleRinse,
      MachineSubstate.descaleFinalWater,
      MachineSubstate.descaleDone,
      MachineSubstate.descaleServiceHold,
    ];

    for (final entry in states.entries) {
      test('${entry.value.name} decodes steps 0 to 10', () {
        expect(entry.key.hexValue, isIn([0x0A, 0x18, 0x19]));
        for (var step = 1; step <= 10; step++) {
          final decoded = decode(entry.key, step);
          expect(decoded.state, entry.value);
          expect(decoded.substate, steps[step - 1]);
        }
        expect(decode(entry.key, 0).state, entry.value);
        expect(decode(entry.key, 0).substate, MachineSubstate.idle);
      });
    }

    test('idle decodes 27 and 223', () {
      expect(
        decode(De1StateEnum.idle, 27).substate,
        MachineSubstate.descalePending,
      );
      expect(
        decode(De1StateEnum.idle, 223).substate,
        MachineSubstate.errorTooHotForDescale,
      );
      expect(decode(De1StateEnum.idle, 0).substate, MachineSubstate.idle);
    });

    test('without support the old descale decode does not change', () {
      const old = {
        1: MachineSubstate.preparingForShot,
        5: MachineSubstate.pouring,
        8: MachineSubstate.cleaningStart,
      };
      for (final entry in old.entries) {
        final decoded = decode(
          De1StateEnum.descale,
          entry.key,
          guidedDescale: false,
        );
        expect(decoded.state, MachineState.descaling);
        expect(decoded.substate, entry.value);
      }
      for (final state in [
        De1StateEnum.cooldown,
        De1StateEnum.waterPathRinse,
      ]) {
        expect(
          decode(state, 1, guidedDescale: false).state,
          MachineState.error,
        );
      }
    });
  });
}
