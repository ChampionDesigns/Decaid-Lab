import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/persistence_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/data/shot_record.dart';
import 'package:reaprime/src/models/data/shot_snapshot.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/services/database/database.dart' hide ShotRecord;
import 'package:reaprime/src/services/storage/drift_storage_service.dart';
import 'package:reaprime/src/services/webserver/shot_list_summary.dart';
import 'package:reaprime/src/services/webserver/shots_handler.dart';
import 'package:shelf_plus/shelf_plus.dart';

final _start = DateTime.utc(2026, 11, 30, 8);

ShotSnapshot _sample({
  required double seconds,
  required double pressure,
  required double flow,
  MachineSubstate substate = MachineSubstate.pouring,
}) {
  return ShotSnapshot(
    machine: MachineSnapshot(
      timestamp: _start.add(
        Duration(microseconds: (seconds * 1000000).round()),
      ),
      state: MachineStateSnapshot(
        state: MachineState.espresso,
        substate: substate,
      ),
      flow: flow,
      pressure: pressure,
      targetFlow: 0,
      targetPressure: 0,
      mixTemperature: 92,
      groupTemperature: 92,
      targetMixTemperature: 92,
      targetGroupTemperature: 92,
      profileFrame: 0,
      steamTemperature: 0,
    ),
  );
}

ShotRecord _shot(String id, DateTime timestamp, List<ShotSnapshot> samples) {
  return ShotRecord(
    id: id,
    timestamp: timestamp,
    measurements: samples,
    workflow: WorkflowController().currentWorkflow,
  );
}

final _fixtureSamples = [
  _sample(
    seconds: 0,
    pressure: 2.0,
    flow: 4.0,
    substate: MachineSubstate.preinfusion,
  ),
  _sample(seconds: 10, pressure: 9.1, flow: 2.0),
  _sample(seconds: 20, pressure: 8.0, flow: 1.8),
  _sample(
    seconds: 28.4,
    pressure: 3.0,
    flow: 0.4,
    substate: MachineSubstate.pouringDone,
  ),
];

void main() {
  late AppDatabase db;
  late PersistenceController persistence;
  late Handler handler;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    persistence = PersistenceController(
      storageService: DriftStorageService(db),
    );
    final app = Router().plus;
    ShotsHandler(controller: persistence).addRoutes(app);
    handler = app.call;
  });

  tearDown(() async {
    persistence.dispose();
    await db.close();
  });

  Future<Map<String, Map<String, dynamic>>> listItemsById(String path) async {
    final response = await handler(
      Request('GET', Uri.parse('http://localhost$path')),
    );
    expect(response.statusCode, 200);
    final body =
        jsonDecode(await response.readAsString()) as Map<String, dynamic>;
    return {
      for (final item in (body['items'] as List).cast<Map<String, dynamic>>())
        item['id'] as String: item,
    };
  }

  group('GET /api/v1/shots list summary', () {
    test('carries duration, peak pressure and pour average flow', () async {
      await persistence.persistShot(
        _shot('fixture', DateTime.utc(2026, 11, 30, 8), _fixtureSamples),
      );

      final item = (await listItemsById('/api/v1/shots'))['fixture']!;

      expect(item['durationSeconds'], closeTo(28.4, 1e-9));
      expect(item['peakPressureBar'], closeTo(9.1, 1e-9));
      expect(item['averageFlowMlPerSecond'], closeTo(1.9, 1e-9));
      expect(item.containsKey('measurements'), isFalse);
    });

    test('carries null for a shot with no samples', () async {
      await persistence.persistShot(
        _shot('empty', DateTime.utc(2026, 11, 30, 9), const []),
      );

      final item = (await listItemsById('/api/v1/shots'))['empty']!;

      for (final key in const [
        'durationSeconds',
        'peakPressureBar',
        'averageFlowMlPerSecond',
      ]) {
        expect(item.containsKey(key), isTrue, reason: key);
        expect(item[key], isNull, reason: key);
      }
    });

    test('carries a null average flow when no sample was pouring', () async {
      await persistence.persistShot(
        _shot('no-pour', DateTime.utc(2026, 11, 30, 10), [
          _sample(
            seconds: 0,
            pressure: 1.5,
            flow: 3.0,
            substate: MachineSubstate.preinfusion,
          ),
          _sample(
            seconds: 4.5,
            pressure: 2.5,
            flow: 2.0,
            substate: MachineSubstate.preinfusion,
          ),
        ]),
      );

      final item = (await listItemsById('/api/v1/shots'))['no-pour']!;

      expect(item['durationSeconds'], closeTo(4.5, 1e-9));
      expect(item['peakPressureBar'], closeTo(2.5, 1e-9));
      expect(item.containsKey('averageFlowMlPerSecond'), isTrue);
      expect(item['averageFlowMlPerSecond'], isNull);
    });

    test('duration is the span of unsorted samples', () async {
      await persistence.persistShot(
        _shot('unsorted', DateTime.utc(2026, 11, 30, 11), [
          _sample(seconds: 0, pressure: 1, flow: 1),
          _sample(seconds: 10, pressure: 1, flow: 1),
          _sample(seconds: 5, pressure: 1, flow: 1),
        ]),
      );

      final item = (await listItemsById('/api/v1/shots'))['unsorted']!;

      expect(item['durationSeconds'], closeTo(10, 1e-9));
    });

    test('a repeated list read with its ETag gets 304', () async {
      await persistence.persistShot(
        _shot('etag', DateTime.utc(2026, 11, 30, 12), _fixtureSamples),
      );
      final first = await handler(
        Request('GET', Uri.parse('http://localhost/api/v1/shots')),
      );
      final etag = first.headers['etag'];
      expect(etag, isNotNull);

      final second = await handler(
        Request(
          'GET',
          Uri.parse('http://localhost/api/v1/shots'),
          headers: {'if-none-match': etag!},
        ),
      );

      expect(second.statusCode, 304);
    });

    test('filtered and paged list reads carry the summary', () async {
      await persistence.persistShot(
        _shot('older', DateTime.utc(2026, 11, 29), _fixtureSamples),
      );
      await persistence.persistShot(
        _shot('newer', DateTime.utc(2026, 11, 30), const []),
      );

      final items = await listItemsById('/api/v1/shots?limit=1&offset=1');

      expect(items.keys, ['older']);
      expect(items['older']!['peakPressureBar'], closeTo(9.1, 1e-9));
    });
  });

  test('the summary skips non-finite pressure and flow', () {
    final summary = shotListSummary(
      _shot('non-finite', _start, [
        _sample(seconds: 0, pressure: double.nan, flow: double.infinity),
        _sample(seconds: 2, pressure: 6.5, flow: 1.5),
        _sample(seconds: 4, pressure: double.infinity, flow: double.nan),
      ]),
    );

    expect(summary['peakPressureBar'], 6.5);
    expect(summary['averageFlowMlPerSecond'], 1.5);
  });
}
