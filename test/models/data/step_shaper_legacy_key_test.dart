import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/import/parsers/profile_v2_parser.dart';
import 'package:reaprime/src/models/data/native_shaping.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/data/profile_hash.dart';
import 'package:reaprime/src/models/data/profile_record.dart';
import 'package:reaprime/src/models/data/shot_record.dart';
import 'package:reaprime/src/models/data/workflow.dart';

const _oldProfileKey = 'native_shaping';
const _newProfileKey = 'step_shaper';
const _oldMachineKey = 'nativeShaping';
const _newMachineKey = 'stepShaper';
const _hashWithBlock = 'profile:aa9b5c4921561eb65f9b';

Map<String, dynamic> _bundledJson() =>
    jsonDecode(File('assets/defaultProfiles/7g_basket.json').readAsStringSync())
        as Map<String, dynamic>;

Map<String, dynamic> _block() => {
  'version': 2,
  'pump_curve': [
    {'pressure': 1.0, 'flow': 20.0},
    {'pressure': 3.0, 'flow': 12.0},
    {'pressure': 6.0, 'flow': 6.0},
  ],
  'flow_tau': 0.5,
  'flow_mode': 'rise',
  'pressure_tau': 0.5,
  'pressure_mode': 'both',
  'pressure_filter_tau': 0.1,
  'pressure_ramp_tau': 1.0,
  'flow_ramp_tau': 0.2,
};

Map<String, dynamic> _otherBlock() => {
  ..._block(),
  'pump_curve': [
    {'pressure': 2.0, 'flow': 15.0},
  ],
  'flow_tau': 2.0,
  'flow_mode': 'fall',
};

const _retiredBlock = <String, dynamic>{
  'version': 1,
  'pump_curve': [
    {'pressure': 3.0, 'flow': 12.0},
  ],
  'flow_tau': 0.5,
  'ramp_factor': 1.0,
};

Map<String, dynamic> _report() => NativeShapingReport.fromBytes([
  1, 0, 3, 0, //
  0x02, 0x05, 0x19, 0x19, 0x32, 0x0A, 0xC8, //
  0x1E, 0x78, 0x3C, 0x3C, 0x5A, 0x32, 0x78, //
  0x28, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, //
  0, 0, 0, 0, 0, 0, 0,
]).toJson();

Map<String, dynamic> _otherReport() => NativeShapingReport.fromBytes([
  0, 0, 9, 0, //
  0x02, 0x01, 0x0A, 0x0A, 0x32, 0x0A, 0xC8, //
  0, 0, 0, 0, 0, 0, 0, //
  0, 0, 0, 0, 0, 0, 0, //
  0, 0, 0, 0, 0, 0, 0,
]).toJson();

void _expectOnlyNewProfileKey(
  Map<String, dynamic> json,
  Map<String, dynamic> block,
) {
  expect(json[_newProfileKey], block);
  expect(json.containsKey(_oldProfileKey), isFalse);
}

void _expectOnlyNewMachineKey(
  Map<String, dynamic> json,
  Map<String, dynamic> report,
) {
  expect(json[_newMachineKey], report);
  expect(json.containsKey(_oldMachineKey), isFalse);
}

void main() {
  final parsers = <(String, Profile Function(Map<String, dynamic>))>[
    ('fromJson', Profile.fromJson),
    ('fromStoredJson', Profile.fromStoredJson),
    ('fromRecordedJson', Profile.fromRecordedJson),
  ];

  group('the profile Step Shaper key', () {
    for (final (name, parse) in parsers) {
      test('Profile.$name reads the old key and writes only the new '
          'key', () {
        final profile = parse(_bundledJson()..[_oldProfileKey] = _block());

        expect(profile.nativeShaping?.toJson(), _block());
        _expectOnlyNewProfileKey(profile.toJson(), _block());
      });

      test('Profile.$name reads the new key and writes only the new '
          'key', () {
        final profile = parse(_bundledJson()..[_newProfileKey] = _block());

        expect(profile.nativeShaping?.toJson(), _block());
        _expectOnlyNewProfileKey(profile.toJson(), _block());
      });

      test('Profile.$name takes the new key when both keys are '
          'present', () {
        final profile = parse(
          _bundledJson()
            ..[_oldProfileKey] = _otherBlock()
            ..[_newProfileKey] = _block(),
        );

        expect(profile.nativeShaping?.toJson(), _block());
        _expectOnlyNewProfileKey(profile.toJson(), _block());
      });
    }

    test('Profile.fromJson refuses a bad block under the old key', () {
      expect(
        () => Profile.fromJson(
          _bundledJson()..[_oldProfileKey] = {'flow_tau': 6},
        ),
        throwsArgumentError,
      );
    });

    test('Profile.fromRecordedJson keeps a retired block under the old key '
        'and writes it under the new key', () {
      final profile = Profile.fromRecordedJson(
        _bundledJson()..[_oldProfileKey] = _retiredBlock,
      );

      expect(profile.nativeShaping, isNull);
      _expectOnlyNewProfileKey(profile.toJson(), _retiredBlock);
    });

    test('Profile.fromStoredJson drops a retired block under the old '
        'key', () {
      final profile = Profile.fromStoredJson(
        _bundledJson()..[_oldProfileKey] = _retiredBlock,
      );

      expect(profile.nativeShaping, isNull);
      expect(profile.toJson().containsKey(_oldProfileKey), isFalse);
      expect(profile.toJson().containsKey(_newProfileKey), isFalse);
    });

    test('a profile file import reads the old key', () {
      final record = ProfileV2Parser.parse(
        _bundledJson()..[_oldProfileKey] = _block(),
      );

      expect(record.profile.nativeShaping?.toJson(), _block());
      _expectOnlyNewProfileKey(record.toJson()['profile'], _block());
    });

    test('a profile record import reads the old key', () {
      final created = ProfileRecord.create(
        profile: Profile.fromJson(_bundledJson()..[_newProfileKey] = _block()),
      );
      final json = created.toJson();
      final profileJson = Map<String, dynamic>.from(json['profile'] as Map)
        ..remove(_newProfileKey)
        ..[_oldProfileKey] = _block();

      final record = ProfileRecord.fromJson({...json, 'profile': profileJson});

      expect(record.profile.nativeShaping?.toJson(), _block());
      expect(record.id, created.id);
      _expectOnlyNewProfileKey(record.toJson()['profile'], _block());
    });
  });

  group('the profile hash', () {
    for (final key in [_oldProfileKey, _newProfileKey]) {
      test('a profile with the block read from "$key" keeps the hash of the '
          'earlier version', () {
        final profile = Profile.fromJson(_bundledJson()..[key] = _block());

        expect(ProfileHash.calculateProfileHash(profile), _hashWithBlock);
      });
    }

    test('a profile without the block keeps its hash', () {
      expect(
        ProfileHash.calculateProfileHash(Profile.fromJson(_bundledJson())),
        'profile:1bec85b46616fd97e60e',
      );
    });
  });

  group('the shot record Step Shaper key', () {
    Map<String, dynamic> workflowJson(Map<String, dynamic> machine) => {
      'id': 'wf',
      'name': 'Workflow',
      'description': '',
      'profile': _bundledJson()..[_oldProfileKey] = _block(),
      'machine': machine,
    };

    Map<String, dynamic> shotJson(Map<String, dynamic> machine) => {
      'id': 'shot-old',
      'timestamp': '2026-11-01T10:00:00.000Z',
      'measurements': const <dynamic>[],
      'workflow': workflowJson(machine),
    };

    test('WorkflowMachine.fromJson reads the old key and writes only the '
        'new key', () {
      final machine = WorkflowMachine.fromJson({_oldMachineKey: _report()});

      expect(machine.nativeShaping?.toJson(), _report());
      _expectOnlyNewMachineKey(machine.toJson(), _report());
    });

    test('WorkflowMachine.fromJson reads the new key', () {
      final machine = WorkflowMachine.fromJson({_newMachineKey: _report()});

      expect(machine.nativeShaping?.toJson(), _report());
      _expectOnlyNewMachineKey(machine.toJson(), _report());
    });

    test('WorkflowMachine.fromJson takes the new key when both keys are '
        'present', () {
      final machine = WorkflowMachine.fromJson({
        _oldMachineKey: _otherReport(),
        _newMachineKey: _report(),
      });

      expect(machine.nativeShaping?.toJson(), _report());
      _expectOnlyNewMachineKey(machine.toJson(), _report());
    });

    for (final (name, parse)
        in <(String, ShotRecord Function(Map<String, dynamic>))>[
          ('fromJson', ShotRecord.fromJson),
          ('fromRecordedJson', ShotRecord.fromRecordedJson),
        ]) {
      test('ShotRecord.$name reads both old keys and writes only the new '
          'keys', () {
        final shot = parse(shotJson({_oldMachineKey: _report()}));

        expect(shot.workflow.machine?.nativeShaping?.toJson(), _report());
        expect(shot.workflow.profile.nativeShaping?.toJson(), _block());
        final workflow = shot.toJson()['workflow'] as Map<String, dynamic>;
        _expectOnlyNewMachineKey(
          workflow['machine'] as Map<String, dynamic>,
          _report(),
        );
        _expectOnlyNewProfileKey(
          workflow['profile'] as Map<String, dynamic>,
          _block(),
        );
      });
    }

    for (final (name, parse)
        in <(String, Workflow Function(Map<String, dynamic>))>[
          ('fromJson', Workflow.fromJson),
          ('fromStoredJson', Workflow.fromStoredJson),
          ('fromRecordedJson', Workflow.fromRecordedJson),
        ]) {
      test('Workflow.$name reads the old profile key', () {
        final workflow = parse(workflowJson({}));

        expect(workflow.profile.nativeShaping?.toJson(), _block());
        _expectOnlyNewProfileKey(
          workflow.toJson()['profile'] as Map<String, dynamic>,
          _block(),
        );
      });
    }
  });
}
