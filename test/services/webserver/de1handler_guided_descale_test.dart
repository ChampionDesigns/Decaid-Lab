import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/device/de1_interface.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle_mmr.dart';
import 'package:reaprime/src/models/device/impl/bengle/mock_bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf_plus/shelf_plus.dart';

import '../../helpers/fake_ble_transport.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/test_de1.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

const _limit = Duration(seconds: 6);
const _readRoutes = ['descale', 'descale/record'];
const _notSupported = {'error': 'guidedDescale not supported'};

typedef _Result = ({int status, dynamic body});

class _Api {
  _Api(this.controller, this._handler);

  final De1Controller controller;
  final Handler _handler;

  Future<_Result> send(String method, String path, [Object? body]) async {
    final response = await Future.sync(
      () => _handler(
        Request(
          method,
          Uri.parse('http://localhost/api/v1/machine/$path'),
          body: body is String
              ? body
              : (body == null ? null : jsonEncode(body)),
        ),
      ),
    ).timeout(_limit);
    final text = await response.readAsString();
    return (
      status: response.statusCode,
      body: text.isEmpty ? null : jsonDecode(text),
    );
  }

  Future<_Result> get(String path) => send('GET', path);

  Future<_Result> start(String phase) =>
      send('POST', 'descale/start', {'phase': phase});

  Future<_Result> command(Object? action, Object? promptNumber) => send(
    'POST',
    'descale/command',
    {'action': action, 'promptNumber': promptNumber},
  );
}

Future<_Api> _api([
  De1Interface? machine,
  Future<void> Function()? afterConnect,
]) async {
  final controller = De1Controller(controller: DeviceController(const []));
  addTearDown(controller.dispose);
  final settings = SettingsController(MockSettingsService());
  await settings.loadSettings();
  final app = Router().plus;
  De1Handler(
    controller: controller,
    settingsController: settings,
    scaleController: TestScaleController(TestScale()),
    workflowController: WorkflowController(),
  ).addRoutes(app);
  if (machine != null) {
    await controller.connectToDe1(machine).timeout(_limit);
    await afterConnect?.call();
    final generation = controller.connectionGeneration;
    await controller.initSettled
        .firstWhere((settled) => settled == generation)
        .timeout(_limit);
  }
  return _Api(controller, app.call);
}

Future<(_Api, FakeBleTransport)> _bengleApi({int featureCaps = 0x4}) async {
  final transport = FakeBleTransport();
  transport.queueOnConnectResponses(v13Model: 128);
  transport.queuePaletteHydrationResponses();
  transport.queueMmrResponseInt(BengleMmr.featureCaps, featureCaps);
  for (final item in [
    MMRItem.targetSteamFlow,
    MMRItem.hotWaterFlowRate,
    MMRItem.flushFlowRate,
    MMRItem.flushTimeout,
    MMRItem.flushTemp,
  ]) {
    transport.queueMmrResponseInt(item, 0);
  }
  final bengle = Bengle(transport: transport);
  addTearDown(bengle.dispose);
  final api = await _api(bengle, transport.completeStepShaperConnectRead);
  await _emitState(transport, De1StateEnum.idle);
  transport.writes.clear();
  return (api, transport);
}

Future<void> _emitState(FakeBleTransport transport, De1StateEnum state) async {
  transport.emitNotification(Endpoint.stateInfo, [state.hexValue, 0]);
  await pumpEventQueue();
  transport.writes.clear();
}

List<List<int>> _descaleTraffic(FakeBleTransport transport) => transport.writes
    .where(
      (w) =>
          w.characteristicUUID != Endpoint.readFromMMR.uuid ||
          (w.data[2] == 0x3A && w.data[3] >= 0xF0) ||
          w.data[2] == 0x3B,
    )
    .map((w) => w.data.toList())
    .toList();

List<int> _stateRequests(FakeBleTransport transport) => transport.writes
    .where((w) => w.characteristicUUID == Endpoint.requestedState.uuid)
    .map((w) => w.data.single)
    .toList();

void main() {
  group('without support', () {
    test('each route gives 404 and sends nothing', () async {
      final (api, transport) = await _bengleApi(featureCaps: 0);
      for (final target in [api, await _api(TestDe1())]) {
        final results = [
          for (final route in _readRoutes) await target.get(route),
          await target.start('cooldown'),
          await target.command(1, 1),
        ];
        for (final result in results) {
          expect(result.status, 404);
          expect(result.body, _notSupported);
        }
        final capabilities = await target.get('capabilities');
        expect(
          capabilities.body['capabilities'],
          isNot(contains('guidedDescale')),
        );
      }
      expect(_descaleTraffic(transport), isEmpty);
    });

    test('descaling goes to the machine and the new states give 400', () async {
      final machine = TestDe1();
      final api = await _api(machine);

      expect((await api.send('PUT', 'state/descaling')).status, 200);
      for (final state in ['cooldown', 'waterPathRinse']) {
        final result = await api.send('PUT', 'state/$state');
        expect(result.status, 400, reason: state);
        expect(result.body['error'], isA<String>());
      }
      expect(machine.requestedStates, [MachineState.descaling]);
    });
  });

  test('no machine gives the same answer as pistonPurge', () async {
    final api = await _api();
    final expected = await api.get('pistonPurge');
    for (final result in [
      for (final route in _readRoutes) await api.get(route),
      await api.start('cooldown'),
      await api.command(1, 1),
    ]) {
      expect(result.status, expected.status);
      expect(result.body, expected.body);
    }
  });

  group('with support', () {
    test('the capabilities list guidedDescale', () async {
      final (api, _) = await _bengleApi();
      final result = await api.get('capabilities');
      expect(result.body['capabilities'], contains('guidedDescale'));
    });

    test('the status is read on each call', () async {
      final (api, transport) = await _bengleApi();
      const bytes = [
        3, 2, 17, 0x01, 0x09, 0, 178, 255, //
        0xFF, 0xFF, 0x38, 0x04, 0x38, 0x04, 160, 3,
      ];
      transport.queueMmrResponseRawSequence(BengleMmr.descaleStatus, [
        bytes,
        [4, 0, 0, ...bytes.skip(3)],
      ]);

      final first = await api.get('descale');
      expect(first.status, 200);
      expect(first.body, {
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
        'tankCheck': 3,
      });
      expect((await api.get('descale')).body['step'], 4);
    });

    test('a status read without a reply gives 504', () async {
      final (api, transport) = await _bengleApi();
      transport.dropNextMmrResponses = 1;
      expect((await api.get('descale')).status, 504);
    });

    test('a bad start body gives 400', () async {
      final (api, transport) = await _bengleApi();
      for (final body in [
        {'phase': 'descale'},
        {'phase': 1},
        <String, Object?>{},
        '[]',
        'x',
      ]) {
        final result = await api.send('POST', 'descale/start', body);
        expect(result.status, 400, reason: '$body');
        expect(result.body['error'], isA<String>());
      }
      expect(transport.writes, isEmpty);
    });

    for (final (phase, request, permitted) in [
      ('cooldown', 0x18, [De1StateEnum.idle]),
      ('acid', 0x0A, [De1StateEnum.idle, De1StateEnum.refill]),
      (
        'rinse',
        0x19,
        [De1StateEnum.idle, De1StateEnum.refill, De1StateEnum.busy],
      ),
    ]) {
      test('the start table of $phase', () async {
        final (api, transport) = await _bengleApi();
        for (final state in [
          De1StateEnum.idle,
          De1StateEnum.refill,
          De1StateEnum.busy,
          De1StateEnum.espresso,
        ]) {
          await _emitState(transport, state);
          final result = await api.start(phase);
          if (permitted.contains(state)) {
            expect(result.status, 202, reason: state.name);
            expect(result.body, {'requestSent': true});
            expect(_stateRequests(transport), [request], reason: state.name);
          } else {
            expect(result.status, 409, reason: state.name);
            expect(result.body.keys, ['error']);
            expect(transport.writes, isEmpty, reason: state.name);
          }
        }
      });
    }

    test('a second start gives 409 while the first one waits', () async {
      final (api, transport) = await _bengleApi();
      final first = api.start('acid');
      final second = await api.start('acid');
      expect((await first).status, 202);
      expect(second.status, 409);
      expect(_stateRequests(transport), [0x0A]);
    });

    test('a command writes the row, and a bad one gives 400', () async {
      final (api, transport) = await _bengleApi();
      for (final (action, promptNumber) in [
        (0, 1),
        (10, 1),
        (1, -1),
        (1, 256),
        (1.5, 1),
        ('1', 1),
        (1, null),
      ]) {
        final result = await api.command(action, promptNumber);
        expect(result.status, 400, reason: '$action $promptNumber');
      }
      expect(transport.writes, isEmpty);

      for (final (action, promptNumber) in [(1, 255), (8, 0), (9, 17)]) {
        transport.writes.clear();
        final result = await api.command(action, promptNumber);
        expect(result.status, 202);
        expect(result.body, {'commandSent': true});
        expect(transport.writes.single.data.sublist(0, 8), [
          4, 0x80, 0x3B, 0x00, action, promptNumber, 0, 0, //
        ]);
      }
    });

    test('action 1 at the tank prompt goes to the machine', () async {
      final (api, transport) = await _bengleApi();
      await _emitState(transport, De1StateEnum.waterPathRinse);
      transport.queueMmrResponseRaw(BengleMmr.descaleStatus, [
        7, 8, 21, 0x11, 0x09, 5, 255, 255, //
        0xFF, 0xFF, 0x38, 0x04, 0x38, 0x04, 160, 0,
      ]);
      final status = (await api.get('descale')).body;
      expect(status['prompt'], 8);
      expect(status['cause'], 5);
      transport.writes.clear();

      final result = await api.command(1, status['promptNumber']);

      expect(result.status, 202);
      expect(transport.writes.single.data.sublist(0, 8), [
        4, 0x80, 0x3B, 0x00, 1, 21, 0, 0, //
      ]);
    });

    test('a state request outside a start gives 409', () async {
      final (api, transport) = await _bengleApi();
      for (final state in ['descaling', 'cooldown', 'waterPathRinse']) {
        final result = await api.send('PUT', 'state/$state');
        expect(result.status, 409, reason: state);
        expect(result.body['type'], 'guided_descale_required');
        expect(result.body['error'], isA<String>());
      }
      expect(transport.writes, isEmpty);
    });

    test('idle goes to the machine without a status read', () async {
      final (api, transport) = await _bengleApi();
      expect((await api.send('PUT', 'state/idle')).status, 200);
      expect(transport.writes, hasLength(1));
      expect(_stateRequests(transport), [0x02]);
    });
  });

  group('mock', () {
    late MockBengle machine;
    late _Api api;

    setUp(() async {
      machine = MockBengle(
        simulationTickInterval: const Duration(milliseconds: 10),
      );
      addTearDown(machine.disconnect);
      api = await _api(machine);
      await machine.currentSnapshot
          .firstWhere((s) => s.state.state == MachineState.idle)
          .timeout(_limit);
    });

    Future<Map<String, dynamic>> untilStatus(
      bool Function(Map<String, dynamic>) matches,
    ) async {
      final clock = Stopwatch()..start();
      while (clock.elapsed < _limit) {
        final result = await api.get('descale');
        expect(result.status, 200);
        final status = result.body as Map<String, dynamic>;
        if (matches(status)) return status;
        await machine.currentSnapshot.first.timeout(_limit);
      }
      fail('the simulator did not reach the status');
    }

    Future<void> untilState(MachineState state) => machine.currentSnapshot
        .firstWhere((s) => s.state.state == state)
        .timeout(_limit);

    test('a full normal run from the start to the record', () async {
      final none = await api.get('descale/record');
      expect(none.body['result'], 0);
      expect(none.body['acidVolume'], isNull);
      final seen = <MachineStateSnapshot>[];
      final subscription = machine.currentSnapshot.listen((snapshot) {
        final state = snapshot.state;
        if (seen.isEmpty ||
            seen.last.state != state.state ||
            seen.last.substate != state.substate) {
          seen.add(state);
        }
      });
      addTearDown(subscription.cancel);
      final numbers = <int>{};

      Future<void> answer(int prompt, int action) async {
        final status = await untilStatus(
          (s) => s['prompt'] == prompt && [null, 1, 6].contains(s['tankCheck']),
        );
        await machine.currentSnapshot.first;
        final number = status['promptNumber'] as int;
        expect(number, isNot(0));
        expect(numbers.add(number), isTrue);
        await api.command(action, number + 1);
        await api.command(3, number);
        expect((await api.get('descale')).body['promptNumber'], number);
        expect((await api.command(action, number)).status, 202);
        expect((await api.get('descale')).body['prompt'], 0);
      }

      expect((await api.start('cooldown')).status, 202);
      await untilState(MachineState.cooldown);
      expect((await api.start('acid')).status, 409);
      await answer(1, 1);
      await untilState(MachineState.idle);
      expect((await api.get('descale')).body['step'], 2);

      expect((await api.start('acid')).status, 202);
      await answer(2, 2);
      await answer(4, 1);
      await answer(8, 1);
      await answer(5, 1);
      final end = await untilStatus((s) => s['step'] == 0 && !s['acidFlag']);
      expect(end['promptNumber'], 0);
      final record = (await api.get('descale/record')).body;
      expect(record['result'], 1);
      expect(record['step'], 9);
      expect(record['passes'], 1);
      expect(record['sessionCount'], 1);
      expect(record['acidVolume']['return'], isA<int>());

      expect(
        seen.map((s) => s.substate),
        containsAllInOrder([
          MachineSubstate.descalePrecheck,
          MachineSubstate.descaleCool,
          MachineSubstate.descalePending,
          MachineSubstate.descaleAcidIn,
          MachineSubstate.descaleAcidCharge,
          MachineSubstate.descaleAcidPass,
          MachineSubstate.descaleWaterIn,
          MachineSubstate.descaleRinse,
          MachineSubstate.descaleFinalWater,
          MachineSubstate.descaleDone,
        ]),
      );
    });

    test('idle ends the session before the acid prompt', () async {
      await api.start('cooldown');
      await api.send('PUT', 'state/idle');
      final status = (await api.get('descale')).body;
      expect(status['step'], 0);
      expect(status['acidFlag'], isFalse);
    });

    test('idle after the acid prompt goes to the rinse', () async {
      await api.start('cooldown');
      final prompt = await untilStatus((s) => s['prompt'] == 1);
      await api.command(1, prompt['promptNumber']);
      await untilState(MachineState.idle);
      await api.start('acid');
      final acid = await untilStatus((s) => s['prompt'] == 2);
      await api.command(8, 0);
      final next = (await api.get('descale')).body;
      expect(next['prompt'], 2);
      expect(next['promptNumber'], isNot(acid['promptNumber']));

      await api.send('PUT', 'state/idle');

      final status = (await api.get('descale')).body;
      expect(status['step'], 6);
      expect(status['prompt'], 4);
      expect(status['acidFlag'], isTrue);
      await untilState(MachineState.waterPathRinse);
    });
  });
}
