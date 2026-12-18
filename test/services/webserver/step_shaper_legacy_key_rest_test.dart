import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/profile_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/data/profile_record.dart';
import 'package:reaprime/src/models/device/impl/mock_de1/mock_de1.dart';
import 'package:reaprime/src/services/database/database.dart'
    hide ProfileRecord;
import 'package:reaprime/src/services/storage/drift_profile_storage.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf_plus/shelf_plus.dart';

import '../../helpers/mock_device_discovery_service.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

const _oldProfileKey = 'native_shaping';
const _newProfileKey = 'step_shaper';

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

Map<String, dynamic> _otherBlock() => {
  ..._block(),
  'pump_curve': [
    {'pressure': 2.0, 'flow': 15.0},
  ],
  'flow_tau': 2.0,
};

Map<String, dynamic> _plainProfileJson() =>
    jsonDecode(File('assets/defaultProfiles/7g_basket.json').readAsStringSync())
          as Map<String, dynamic>
      ..['title'] = 'Old key';

Map<String, dynamic> _profileJson(Map<String, Object?> keys) => {
  ..._plainProfileJson(),
  ...keys,
};

class _CapturingDe1 extends MockDe1 {
  final List<Profile> profiles = [];

  @override
  Future<void> setProfile(Profile profile) async => profiles.add(profile);
}

void _expectOnlyNewKey(Map<dynamic, dynamic> profile, Object? block) {
  expect(profile[_newProfileKey], block);
  expect(profile.containsKey(_oldProfileKey), isFalse);
}

void main() {
  final keyCases = <(String, Map<String, Object?>, Map<String, dynamic>)>[
    ('the old key', {_oldProfileKey: _block()}, _block()),
    ('the new key', {_newProfileKey: _block()}, _block()),
    (
      'both keys',
      {_oldProfileKey: _otherBlock(), _newProfileKey: _block()},
      _block(),
    ),
  ];

  group('profile endpoints', () {
    late AppDatabase db;
    late ProfileController controller;
    late Handler handler;

    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
      controller = ProfileController(storage: DriftProfileStorageService(db));
      final app = Router().plus;
      ProfileHandler(controller: controller).addRoutes(app);
      handler = app.call;
    });
    tearDown(() async {
      controller.dispose();
      await db.close();
    });

    Future<(int, Object?)> send(String method, String path, Object body) async {
      final response = await handler(
        Request(
          method,
          Uri.parse('http://localhost$path'),
          body: jsonEncode(body),
        ),
      );
      final text = await response.readAsString();
      return (response.statusCode, jsonDecode(text));
    }

    Future<Map<String, dynamic>> storedRow(String id) async =>
        (await (db.select(
          db.profileRecords,
        )..where((p) => p.id.equals(id))).getSingle()).profileJson;

    for (final (label, keys, expected) in keyCases) {
      test('POST /api/v1/profiles with $label stores the block under only '
          'the new key', () async {
        final (status, body) = await send('POST', '/api/v1/profiles', {
          'profile': _profileJson(keys),
        });

        expect(status, 201, reason: '$body');
        final record = body as Map<String, dynamic>;
        _expectOnlyNewKey(record['profile'] as Map, expected);
        _expectOnlyNewKey(await storedRow(record['id'] as String), expected);
      });

      test('PUT /api/v1/profiles/<id> with $label stores the block under only '
          'the new key', () async {
        final created = await controller.create(
          profile: Profile.fromJson(_plainProfileJson()),
        );

        final (status, body) = await send(
          'PUT',
          '/api/v1/profiles/${Uri.encodeComponent(created.id)}',
          {'profile': _profileJson(keys)},
        );

        expect(status, 200, reason: '$body');
        final record = body as Map<String, dynamic>;
        _expectOnlyNewKey(record['profile'] as Map, expected);
        _expectOnlyNewKey(await storedRow(record['id'] as String), expected);
      });

      test('POST /api/v1/profiles/import with $label stores the block under '
          'only the new key', () async {
        final record = ProfileRecord.create(
          profile: Profile.fromJson(_profileJson(keys)),
        );
        final recordJson = record.toJson()..['profile'] = _profileJson(keys);

        final (status, body) = await send('POST', '/api/v1/profiles/import', [
          recordJson,
        ]);

        expect(status, 200, reason: '$body');
        expect((body as Map)['imported'], 1);
        _expectOnlyNewKey(await storedRow(record.id), expected);
      });
    }
  });

  group('POST /api/v1/machine/profile', () {
    late _CapturingDe1 de1;
    late Handler handler;

    setUp(() async {
      final deviceController = DeviceController([MockDeviceDiscoveryService()]);
      await deviceController.initialize();
      addTearDown(deviceController.dispose);
      final controller = De1Controller(controller: deviceController);
      addTearDown(controller.dispose);
      de1 = _CapturingDe1();
      await controller.connectToDe1(de1);
      await controller.initSettled.firstWhere(
        (generation) => generation != null,
      );
      de1.profiles.clear();
      final settingsController = SettingsController(MockSettingsService());
      await settingsController.loadSettings();
      final app = Router().plus;
      De1Handler(
        controller: controller,
        settingsController: settingsController,
        scaleController: TestScaleController(TestScale()),
        workflowController: WorkflowController(),
      ).addRoutes(app);
      handler = app.call;
    });

    for (final (label, keys, expected) in keyCases) {
      test('with $label sends the block to the machine', () async {
        final response = await handler(
          Request(
            'POST',
            Uri.parse('http://localhost/api/v1/machine/profile'),
            body: jsonEncode(_profileJson(keys)),
          ),
        );

        expect(response.statusCode, 200, reason: await response.readAsString());
        expect(de1.profiles, hasLength(1));
        expect(de1.profiles.single.nativeShaping?.toJson(), expected);
      });
    }
  });
}
