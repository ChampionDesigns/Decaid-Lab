import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/persistence_controller.dart';
import 'package:reaprime/src/controllers/profile_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/data/step_shaper.dart';
import 'package:reaprime/src/models/data/shot_record.dart' as domain;
import 'package:reaprime/src/models/data/workflow.dart' as domain_workflow;
import 'package:reaprime/src/services/database/database.dart';
import 'package:reaprime/src/services/storage/drift_bean_storage.dart';
import 'package:reaprime/src/services/storage/drift_profile_storage.dart';
import 'package:reaprime/src/services/storage/drift_storage_service.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/services/webserver/shots_handler.dart';
import 'package:shelf_plus/shelf_plus.dart';

const _oldProfileKey = 'native_shaping';
const _newProfileKey = 'step_shaper';
const _oldMachineKey = 'nativeShaping';
const _newMachineKey = 'stepShaper';
const _storedProfileId = 'profile:stored-with-old-key';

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

Map<String, dynamic> _profileJson() =>
    jsonDecode(File('assets/defaultProfiles/7g_basket.json').readAsStringSync())
          as Map<String, dynamic>
      ..['title'] = 'Old key';

final _report = StepShaperReport.fromBytes([
  1, 0, 3, 0, //
  0x02, 0x05, 0x19, 0x19, 0x32, 0x0A, 0xC8, //
  0x1E, 0x78, 0x3C, 0x3C, 0x5A, 0x32, 0x78, //
  0x28, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, //
  0, 0, 0, 0, 0, 0, 0,
]);

final _otherReport = StepShaperReport.fromBytes([
  0, 0, 9, 0, //
  0x02, 0x01, 0x0A, 0x0A, 0x32, 0x0A, 0xC8, //
  0, 0, 0, 0, 0, 0, 0, //
  0, 0, 0, 0, 0, 0, 0, //
  0, 0, 0, 0, 0, 0, 0,
]);

Map<String, dynamic> _withOldKeys(Map<String, dynamic> workflowJson) {
  final json = jsonDecode(jsonEncode(workflowJson)) as Map<String, dynamic>;
  final profile = json['profile'] as Map<String, dynamic>;
  profile.remove(_newProfileKey);
  profile[_oldProfileKey] = _block();
  final machine = json['machine'] as Map<String, dynamic>;
  if (machine.containsKey(_newMachineKey)) {
    machine[_oldMachineKey] = machine.remove(_newMachineKey);
  }
  return json;
}

void _expectOnlyNewKeys(Map<String, dynamic> workflow, Object? report) {
  final profile = workflow['profile'] as Map<String, dynamic>;
  expect(profile[_newProfileKey], _block());
  expect(profile.containsKey(_oldProfileKey), isFalse);
  final machine = workflow['machine'] as Map<String, dynamic>;
  expect(machine[_newMachineKey], report);
  expect(machine.containsKey(_oldMachineKey), isFalse);
}

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  group('a saved profile with the old key', () {
    late DriftProfileStorageService storage;
    late ProfileController controller;
    late Handler handler;

    setUp(() async {
      storage = DriftProfileStorageService(db);
      controller = ProfileController(storage: storage);
      final app = Router().plus;
      ProfileHandler(controller: controller).addRoutes(app);
      handler = app.call;
      final now = DateTime.utc(2026, 11, 1);
      await db
          .into(db.profileRecords)
          .insert(
            ProfileRecordsCompanion.insert(
              id: _storedProfileId,
              metadataHash: 'stored-metadata-hash',
              compoundHash: 'stored-compound-hash',
              createdAt: now,
              updatedAt: now,
              profileJson: {..._profileJson(), _oldProfileKey: _block()},
            ),
          );
    });
    tearDown(() => controller.dispose());

    test('loads the block into the profile', () async {
      final record = await storage.get(_storedProfileId);

      expect(record!.profile.stepShaper?.toJson(), _block());
    });

    test('GET /api/v1/profiles/<id> answers with only the new key', () async {
      final response = await handler(
        Request(
          'GET',
          Uri.parse('http://localhost/api/v1/profiles/$_storedProfileId'),
        ),
      );

      expect(response.statusCode, 200);
      final body = jsonDecode(await response.readAsString()) as Map;
      final profile = body['profile'] as Map<String, dynamic>;
      expect(profile[_newProfileKey], _block());
      expect(profile.containsKey(_oldProfileKey), isFalse);
    });

    test('a metadata edit keeps the stored JSON and the block', () async {
      await controller.update(_storedProfileId, metadata: {'note': 'edited'});

      final row = await (db.select(
        db.profileRecords,
      )..where((p) => p.id.equals(_storedProfileId))).getSingle();
      expect(row.metadata, {'note': 'edited'});
      expect(row.profileJson[_oldProfileKey], _block());
      final record = await storage.get(_storedProfileId);
      expect(record!.profile.stepShaper?.toJson(), _block());
    });
  });

  group('a stored shot record with the old keys', () {
    late DriftStorageService storage;
    late PersistenceController persistence;
    late Handler handler;

    setUp(() {
      storage = DriftStorageService(db);
      persistence = PersistenceController(storageService: storage);
      final app = Router().plus;
      ShotsHandler(
        controller: persistence,
        beanStorage: DriftBeanStorageService(db),
      ).addRoutes(app);
      handler = app.call;
    });
    tearDown(() => persistence.dispose());

    Future<void> storeWithOldKeys(String id, {StepShaperReport? report}) async {
      final workflow = WorkflowController().currentWorkflow;
      await storage.storeShot(
        domain.ShotRecord(
          id: id,
          timestamp: DateTime.utc(2026, 11, 23, 8),
          measurements: const [],
          workflow: workflow.copyWith(
            id: workflow.id,
            machine: domain_workflow.WorkflowMachine(
              provenanceStatus:
                  domain_workflow.WorkflowMachineProvenanceStatus.captured,
              model: '128',
              stepShaper: report,
            ),
          ),
        ),
      );
      final row = await (db.select(
        db.shotRecords,
      )..where((s) => s.id.equals(id))).getSingle();
      await (db.update(db.shotRecords)..where((s) => s.id.equals(id))).write(
        ShotRecordsCompanion(
          workflowJson: Value(_withOldKeys(row.workflowJson)),
        ),
      );
    }

    Future<Map<String, dynamic>> send(
      String method,
      String id, [
      Object? body,
    ]) async {
      final response = await handler(
        Request(
          method,
          Uri.parse('http://localhost/api/v1/shots/$id'),
          headers: {'content-type': 'application/json'},
          body: body == null ? null : jsonEncode(body),
        ),
      );
      final text = await response.readAsString();
      expect(response.statusCode, 200, reason: text);
      return jsonDecode(text) as Map<String, dynamic>;
    }

    Map<String, dynamic> machinePatch(String key, Object? value) => {
      'workflow': {
        'machine': {key: value},
      },
    };

    test('loads the report and the block', () async {
      await storeWithOldKeys('reported', report: _report);

      final shot = await storage.getShot('reported');

      expect(shot!.workflow.machine?.stepShaper, _report);
      expect(shot.workflow.profile.stepShaper?.toJson(), _block());
    });

    test('GET /api/v1/shots/<id> answers with only the new keys', () async {
      await storeWithOldKeys('reported', report: _report);

      final body = await send('GET', 'reported');

      _expectOnlyNewKeys(
        body['workflow'] as Map<String, dynamic>,
        _report.toJson(),
      );
    });

    test('a PUT keeps the stored report and answers with only the new '
        'keys', () async {
      await storeWithOldKeys('reported', report: _report);

      final body = await send('PUT', 'reported', {
        'annotations': {'espressoNotes': 'kept'},
      });

      _expectOnlyNewKeys(
        body['workflow'] as Map<String, dynamic>,
        _report.toJson(),
      );
      expect(
        (await storage.getShot('reported'))!.workflow.machine?.stepShaper,
        _report,
      );
    });

    for (final key in [_oldMachineKey, _newMachineKey]) {
      test('a PUT ignores a report under "$key" in the request', () async {
        await storeWithOldKeys('reported', report: _report);

        final body = await send(
          'PUT',
          'reported',
          machinePatch(key, _otherReport.toJson()),
        );

        _expectOnlyNewKeys(
          body['workflow'] as Map<String, dynamic>,
          _report.toJson(),
        );
        expect(
          (await storage.getShot('reported'))!.workflow.machine?.stepShaper,
          _report,
        );
      });

      test('a PUT cannot add a report under "$key" to a shot that has '
          'none', () async {
        await storeWithOldKeys('unreported');

        final body = await send(
          'PUT',
          'unreported',
          machinePatch(key, _report.toJson()),
        );

        final machine = (body['workflow'] as Map)['machine'] as Map;
        expect(machine.containsKey(_newMachineKey), isFalse);
        expect(machine.containsKey(_oldMachineKey), isFalse);
        expect(
          (await storage.getShot('unreported'))!.workflow.machine?.stepShaper,
          isNull,
        );
      });
    }

    Map<String, dynamic> profilePatch(Map<String, dynamic> profile) => {
      'workflow': {'profile': profile},
    };

    Future<void> expectStoredFlowTau(double flowTau) async {
      final block = (await storage.getShot('reported'))!
          .workflow
          .profile
          .stepShaper!
          .toJson();
      expect(block, {..._block(), 'flow_tau': flowTau});
    }

    for (final key in [_oldProfileKey, _newProfileKey]) {
      test('a PUT merges a block patch under "$key" into the block', () async {
        await storeWithOldKeys('reported', report: _report);

        final body = await send(
          'PUT',
          'reported',
          profilePatch({
            key: {'flow_tau': 1.0},
          }),
        );

        final profile = (body['workflow'] as Map)['profile'] as Map;
        expect(profile.containsKey(_oldProfileKey), isFalse);
        expect(profile[_newProfileKey], {..._block(), 'flow_tau': 1.0});
        await expectStoredFlowTau(1.0);
      });
    }

    test('a PUT block patch under both keys takes the new key', () async {
      await storeWithOldKeys('reported', report: _report);

      await send(
        'PUT',
        'reported',
        profilePatch({
          _oldProfileKey: {'flow_tau': 2.0},
          _newProfileKey: {'flow_tau': 1.0},
        }),
      );

      await expectStoredFlowTau(1.0);
    });
  });
}
