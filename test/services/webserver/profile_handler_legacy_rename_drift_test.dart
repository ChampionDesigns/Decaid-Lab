import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/profile_controller.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/data/profile_record.dart';
import 'package:reaprime/src/services/database/database.dart'
    hide ProfileRecord;
import 'package:reaprime/src/services/storage/drift_profile_storage.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:shelf_plus/shelf_plus.dart';

const _legacyId = 'profile:48a6ef14b76218764576';
const _plainId = 'profile:1bec85b46616fd97e60e';

Map<String, dynamic> _legacyJson({String title = '7g basket'}) =>
    (jsonDecode(
        File('assets/defaultProfiles/7g_basket.json').readAsStringSync(),
      ) as Map<String, dynamic>)
      ..['title'] = title
      ..['de1_emulation'] = true;

void main() {
  late AppDatabase database;
  late DriftProfileStorageService storage;
  late ProfileController controller;
  late Handler handler;

  setUp(() {
    database = AppDatabase(NativeDatabase.memory());
    storage = DriftProfileStorageService(database);
    controller = ProfileController(storage: storage);
    final app = Router().plus;
    ProfileHandler(controller: controller).addRoutes(app);
    handler = app.call;
  });

  tearDown(() async {
    controller.dispose();
    await database.close();
  });

  Future<Response> putProfile(String id, Map<String, dynamic> body) =>
      Future.value(
        handler(
          Request(
            'PUT',
            Uri.parse('http://localhost/api/v1/profiles/$id'),
            body: jsonEncode(body),
          ),
        ),
      );

  Future<ProfileRecord> storeLegacyRow() async {
    final record = ProfileRecord.create(
      profile: Profile.fromJson(_legacyJson()),
    ).copyWith(id: _legacyId);
    await storage.store(record);
    return record;
  }

  test('a title-only PUT keeps the id of a row saved with the old '
      'de1_emulation key', () async {
    await storeLegacyRow();

    final response = await putProfile(_legacyId, {
      'profile': _legacyJson(title: 'Renamed'),
    });

    expect(response.statusCode, 200);
    final body = jsonDecode(await response.readAsString());
    expect(body['id'], _legacyId);
    expect(body['profile']['title'], 'Renamed');
    final stored = await storage.get(_legacyId);
    expect(stored, isNotNull);
    expect(stored!.profile.title, 'Renamed');
    expect(await storage.get(_plainId), isNull);
    expect(await storage.count(), 1);
  });

  test('a title-only PUT renames the legacy row in place when a plain copy '
      'of the same content exists', () async {
    await storeLegacyRow();
    final copy = ProfileRecord.create(
      profile: Profile.fromJson(_legacyJson(title: 'Plain copy')),
    );
    expect(copy.id, _plainId);
    await storage.store(copy);

    final response = await putProfile(_legacyId, {
      'profile': _legacyJson(title: 'Renamed'),
    });

    expect(response.statusCode, 200);
    final body = jsonDecode(await response.readAsString());
    expect(body['id'], _legacyId);
    expect(body['profile']['title'], 'Renamed');
    expect((await storage.get(_legacyId))!.profile.title, 'Renamed');
    expect(await storage.get(_plainId), copy);
    expect(await storage.count(), 2);
  });

  test('a PUT that changes the content of a legacy row still moves it to '
      'the new hash', () async {
    await storeLegacyRow();
    final changed = _legacyJson(title: 'Hotter')..['tank_temperature'] = 30.0;

    final response = await putProfile(_legacyId, {'profile': changed});

    expect(response.statusCode, 200);
    final body = jsonDecode(await response.readAsString());
    expect(body['id'], isNot(_legacyId));
    expect(body['id'], isNot(_plainId));
    expect(await storage.get(_legacyId), isNull);
    expect(await storage.get(body['id'] as String), isNotNull);
  });
}
