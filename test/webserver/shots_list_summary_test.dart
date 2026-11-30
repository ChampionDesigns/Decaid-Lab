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
  MachineState state = MachineState.espresso,
  MachineSubstate substate = MachineSubstate.pouring,
}) {
  return ShotSnapshot(
    machine: MachineSnapshot(
      timestamp: _start.add(
        Duration(microseconds: (seconds * 1000000).round()),
      ),
      state: MachineStateSnapshot(state: state, substate: substate),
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
    pressure: 11.0,
    flow: 5.0,
    state: MachineState.heating,
    substate: MachineSubstate.idle,
  ),
  _sample(
    seconds: 2,
    pressure: 0.5,
    flow: 0,
    substate: MachineSubstate.preparingForShot,
  ),
  _sample(
    seconds: 5,
    pressure: 2.0,
    flow: 0.1,
    substate: MachineSubstate.preinfusion,
  ),
  _sample(seconds: 15, pressure: 9.1, flow: 2.0),
  _sample(seconds: 25, pressure: 8.0, flow: 1.8),
  _sample(seconds: 33.4, pressure: 6.0, flow: 1.9),
  _sample(
    seconds: 40,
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
    test('carries duration, peak pressure and average flow of the shot '
        'samples', () async {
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

    test('heating samples before the pour are not shot samples', () async {
      await persistence.persistShot(
        _shot('heating-first', DateTime.utc(2026, 11, 30, 10), [
          _sample(
            seconds: 0,
            pressure: 12.0,
            flow: 6.0,
            state: MachineState.heating,
            substate: MachineSubstate.idle,
          ),
          _sample(
            seconds: 10,
            pressure: 3.0,
            flow: 1.0,
            substate: MachineSubstate.preinfusion,
          ),
          _sample(seconds: 20, pressure: 8.0, flow: 2.0),
        ]),
      );

      final item = (await listItemsById('/api/v1/shots'))['heating-first']!;

      expect(item['durationSeconds'], closeTo(10, 1e-9));
      expect(item['peakPressureBar'], closeTo(8.0, 1e-9));
      expect(item['averageFlowMlPerSecond'], closeTo(1.5, 1e-9));
    });

    test('samples after the pour are not shot samples', () async {
      await persistence.persistShot(
        _shot('after-pour', DateTime.utc(2026, 11, 30, 10, 30), [
          _sample(seconds: 0, pressure: 6.0, flow: 1.0),
          _sample(seconds: 8, pressure: 7.0, flow: 3.0),
          _sample(
            seconds: 12,
            pressure: 10.0,
            flow: 5.0,
            substate: MachineSubstate.pouringDone,
          ),
          _sample(
            seconds: 20,
            pressure: 10.5,
            flow: 6.0,
            state: MachineState.hotWater,
            substate: MachineSubstate.pouring,
          ),
        ]),
      );

      final item = (await listItemsById('/api/v1/shots'))['after-pour']!;

      expect(item['durationSeconds'], closeTo(8, 1e-9));
      expect(item['peakPressureBar'], closeTo(7.0, 1e-9));
      expect(item['averageFlowMlPerSecond'], closeTo(2.0, 1e-9));
    });

    test('a preinfusion sample counts in the average flow', () async {
      await persistence.persistShot(
        _shot('preinfusion', DateTime.utc(2026, 11, 30, 11, 30), [
          _sample(
            seconds: 0,
            pressure: 2.0,
            flow: 4.0,
            substate: MachineSubstate.preinfusion,
          ),
          _sample(seconds: 10, pressure: 9.0, flow: 2.0),
        ]),
      );

      final item = (await listItemsById('/api/v1/shots'))['preinfusion']!;

      expect(item['averageFlowMlPerSecond'], closeTo(3.0, 1e-9));
    });

    test('a shot of preinfusion samples only has an average flow', () async {
      await persistence.persistShot(
        _shot('preinfusion-only', DateTime.utc(2026, 11, 30, 11, 45), [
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

      final item = (await listItemsById('/api/v1/shots'))['preinfusion-only']!;

      expect(item['durationSeconds'], closeTo(4.5, 1e-9));
      expect(item['peakPressureBar'], closeTo(2.5, 1e-9));
      expect(item['averageFlowMlPerSecond'], closeTo(2.5, 1e-9));
    });

    test('the average flow skips flow below 0.2 mL/s', () async {
      await persistence.persistShot(
        _shot('low-flow', DateTime.utc(2026, 11, 30, 12, 30), [
          _sample(
            seconds: 0,
            pressure: 2.0,
            flow: 0.1,
            substate: MachineSubstate.preinfusion,
          ),
          _sample(seconds: 5, pressure: 4.0, flow: 0.19),
          _sample(seconds: 10, pressure: 8.0, flow: 0.2),
          _sample(seconds: 15, pressure: 9.0, flow: 1.8),
        ]),
      );

      final item = (await listItemsById('/api/v1/shots'))['low-flow']!;

      expect(item['averageFlowMlPerSecond'], closeTo(1.0, 1e-9));
    });

    test(
      'the average flow is null when no shot sample reaches 0.2 mL/s',
      () async {
        await persistence.persistShot(
          _shot('no-flow', DateTime.utc(2026, 11, 30, 12, 45), [
            _sample(
              seconds: 0,
              pressure: 2.0,
              flow: 0.0,
              substate: MachineSubstate.preinfusion,
            ),
            _sample(seconds: 6, pressure: 3.0, flow: 0.1),
          ]),
        );

        final item = (await listItemsById('/api/v1/shots'))['no-flow']!;

        expect(item['durationSeconds'], closeTo(6, 1e-9));
        expect(item['peakPressureBar'], closeTo(3.0, 1e-9));
        expect(item.containsKey('averageFlowMlPerSecond'), isTrue);
        expect(item['averageFlowMlPerSecond'], isNull);
      },
    );

    test('a shot with samples but no shot sample carries null', () async {
      await persistence.persistShot(
        _shot('no-shot-sample', DateTime.utc(2026, 11, 30, 13, 30), [
          _sample(
            seconds: 0,
            pressure: 1.0,
            flow: 1.0,
            state: MachineState.heating,
            substate: MachineSubstate.idle,
          ),
          _sample(
            seconds: 3,
            pressure: 0.5,
            flow: 0.0,
            substate: MachineSubstate.preparingForShot,
          ),
          _sample(
            seconds: 9,
            pressure: 4.0,
            flow: 2.0,
            state: MachineState.hotWater,
            substate: MachineSubstate.pouring,
          ),
        ]),
      );

      final item = (await listItemsById('/api/v1/shots'))['no-shot-sample']!;

      for (final key in const [
        'durationSeconds',
        'peakPressureBar',
        'averageFlowMlPerSecond',
      ]) {
        expect(item.containsKey(key), isTrue, reason: key);
        expect(item[key], isNull, reason: key);
      }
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

    test('a stored shot with very large flows does not fail the list '
        'read', () async {
      await persistence.persistShot(
        _shot('huge-flow', DateTime.utc(2026, 11, 30, 10), [
          _sample(seconds: 0, pressure: 9.0, flow: 1e308),
          _sample(seconds: 5, pressure: 9.0, flow: 1e308),
        ]),
      );
      await persistence.persistShot(
        _shot('fixture', DateTime.utc(2026, 11, 30, 8), _fixtureSamples),
      );

      final items = await listItemsById('/api/v1/shots');

      expect(items.keys, unorderedEquals(['huge-flow', 'fixture']));
      final hugeFlow = items['huge-flow']!['averageFlowMlPerSecond'];
      expect(hugeFlow == null || (hugeFlow as num).isFinite, isTrue);
      expect(items['fixture']!['averageFlowMlPerSecond'], closeTo(1.9, 1e-9));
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
