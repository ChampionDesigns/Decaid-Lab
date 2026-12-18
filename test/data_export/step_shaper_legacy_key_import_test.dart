import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/persistence_controller.dart';
import 'package:reaprime/src/controllers/profile_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/data/native_shaping.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/data/profile_record.dart';
import 'package:reaprime/src/services/database/database.dart'
    hide ProfileRecord;
import 'package:reaprime/src/services/storage/drift_profile_storage.dart';
import 'package:reaprime/src/services/storage/drift_storage_service.dart';
import 'package:reaprime/src/services/webserver/data_export/data_export_section.dart';
import 'package:reaprime/src/services/webserver/data_export/profile_export_section.dart';
import 'package:reaprime/src/services/webserver/data_export/shot_export_section.dart';
import 'package:reaprime/src/services/webserver/data_export/steam_export_section.dart';
import 'package:reaprime/src/services/webserver/data_export/workflow_export_section.dart';

import 'streaming_test_helpers.dart';

const _oldProfileKey = 'native_shaping';
const _newProfileKey = 'step_shaper';
const _oldMachineKey = 'nativeShaping';
const _newMachineKey = 'stepShaper';

Map<String, dynamic> _block() => {
  'version': 2,
  'pump_curve': [
    {'pressure': 1.0, 'flow': 20.0},
    {'pressure': 3.0, 'flow': 12.0},
  ],
  'flow_tau': 0.5,
  'flow_mode': 'both',
  'pressure_tau': 0.5,
  'pressure_mode': 'rise',
  'pressure_filter_tau': 0.0,
  'pressure_ramp_tau': 1.0,
  'flow_ramp_tau': 0.0,
};

Map<String, dynamic> _report() => NativeShapingReport.fromBytes([
  1, 0, 3, 0, //
  0x02, 0x05, 0x19, 0x19, 0x32, 0x0A, 0xC8, //
  0x1E, 0x78, 0x3C, 0x3C, 0x5A, 0x32, 0x78, //
  0x28, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, //
  0, 0, 0, 0, 0, 0, 0,
]).toJson();

Map<String, dynamic> _profileJson() =>
    (jsonDecode(
        File('assets/defaultProfiles/7g_basket.json').readAsStringSync(),
      ) as Map<String, dynamic>)
      ..['title'] = 'Old key'
      ..[_oldProfileKey] = _block();

Map<String, dynamic> _workflowJson() => {
  'id': 'wf-old',
  'name': 'Old workflow',
  'description': '',
  'profile': _profileJson(),
  'machine': {'model': '128', _oldMachineKey: _report()},
};

void _expectOnlyNewProfileKey(Map<dynamic, dynamic> profile) {
  expect(profile[_newProfileKey], _block());
  expect(profile.containsKey(_oldProfileKey), isFalse);
}

void _expectOnlyNewMachineKey(Map<dynamic, dynamic> machine) {
  expect(machine[_newMachineKey], _report());
  expect(machine.containsKey(_oldMachineKey), isFalse);
}

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  test('profiles section imports the old key into the block and stores '
      'only the new key', () async {
    final storage = DriftProfileStorageService(db);
    final controller = ProfileController(storage: storage);
    addTearDown(controller.dispose);
    final section = ProfileExportSection(controller: controller);
    final record = ProfileRecord.create(
      profile: Profile.fromJson(_profileJson()),
    );
    final recordJson = record.toJson()..['profile'] = _profileJson();

    final result = await importSectionJson(
      section,
      jsonEncode([recordJson]),
      ConflictStrategy.skip,
    );

    expect(result.errors, isEmpty);
    expect(result.imported, 1);
    final stored = await storage.get(record.id);
    expect(stored!.profile.nativeShaping?.toJson(), _block());
    final row = await db.select(db.profileRecords).getSingle();
    _expectOnlyNewProfileKey(row.profileJson);
  });

  test('workflow section imports the old profile key into the '
      'block', () async {
    final workflows = WorkflowController();
    final section = WorkflowExportSection(controller: workflows);

    final result = await importSectionJson(
      section,
      jsonEncode(_workflowJson()),
      ConflictStrategy.overwrite,
    );

    expect(result.errors, isEmpty);
    expect(workflows.currentWorkflow.profile.nativeShaping?.toJson(), _block());
    _expectOnlyNewProfileKey(workflows.currentWorkflow.toJson()['profile']);
  });

  test('shots section imports both old keys and stores only the new '
      'keys', () async {
    final persistence = PersistenceController(
      storageService: DriftStorageService(db),
    );
    addTearDown(persistence.dispose);
    final section = ShotExportSection(
      controller: persistence,
      pageShots: (limit, {afterTimestamp, afterCreatedAt, afterId}) async =>
          const [],
    );

    final result = await importSectionJson(
      section,
      jsonEncode([
        {
          'id': 'shot-old',
          'timestamp': '2026-11-01T10:00:00.000Z',
          'measurements': const <dynamic>[],
          'workflow': _workflowJson(),
        },
      ]),
      ConflictStrategy.skip,
    );

    expect(result.errors, isEmpty);
    expect(result.imported, 1);
    final shot = await persistence.storageService.getShot('shot-old');
    expect(shot!.workflow.machine?.nativeShaping?.toJson(), _report());
    expect(shot.workflow.profile.nativeShaping?.toJson(), _block());
    final row = await db.select(db.shotRecords).getSingle();
    _expectOnlyNewProfileKey(row.workflowJson['profile'] as Map);
    _expectOnlyNewMachineKey(row.workflowJson['machine'] as Map);
  });

  test('steam section imports the old profile key and stores only the new '
      'key', () async {
    final persistence = PersistenceController(
      storageService: DriftStorageService(db),
    );
    addTearDown(persistence.dispose);
    final section = SteamExportSection(
      controller: persistence,
      pageSteams: (limit, {afterTimestamp, afterCreatedAt, afterId}) async =>
          const [],
    );

    final result = await importSectionJson(
      section,
      jsonEncode([
        {
          'id': 'steam-old',
          'timestamp': '2026-11-01T10:00:00.000Z',
          'measurements': const <dynamic>[],
          'workflow': _workflowJson(),
        },
      ]),
      ConflictStrategy.skip,
    );

    expect(result.errors, isEmpty);
    final row = await db.select(db.steamRecords).getSingle();
    _expectOnlyNewProfileKey(row.workflowJson['profile'] as Map);
  });
}
