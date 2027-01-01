import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/device/de1_interface.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle_mmr.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf_plus/shelf_plus.dart';
import 'package:yaml/yaml.dart';

import '../../helpers/fake_ble_transport.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/test_de1.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

const _limit = Duration(seconds: 6);
const _notSupported = {'error': 'groupCleaning not supported'};

typedef _Result = ({int status, dynamic body});

class _Api {
  _Api(this._handler);

  final Handler _handler;

  Future<_Result> send(String method, String path, [String? body]) async {
    final response = await Future.sync(
      () => _handler(
        Request(
          method,
          Uri.parse('http://localhost/api/v1/machine/$path'),
          body: body,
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

  Future<_Result> start(String run) =>
      send('POST', 'cleaning/start', jsonEncode({'run': run}));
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
  return _Api(app.call);
}

Future<(_Api, FakeBleTransport)> _bengleApi({int featureCaps = 0x8}) async {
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
  transport.emitNotification(Endpoint.stateInfo, [
    De1StateEnum.idle.hexValue,
    0,
  ]);
  await pumpEventQueue();
  transport.writes.clear();
  return (api, transport);
}

List<int> _stateRequests(FakeBleTransport transport) => transport.writes
    .where((w) => w.characteristicUUID == Endpoint.requestedState.uuid)
    .map((w) => w.data.single)
    .toList();

void main() {
  test('a machine without the support gives 404 and gets no request', () async {
    final (bengle, transport) = await _bengleApi(featureCaps: 0x4);
    for (final api in [bengle, await _api(TestDe1())]) {
      for (final result in [
        await api.get('cleaning'),
        await api.start('clean'),
        await api.start('rinse'),
      ]) {
        expect(result.status, 404);
        expect(result.body, _notSupported);
      }
      final capabilities = await api.get('capabilities');
      expect(
        capabilities.body['capabilities'],
        isNot(contains('groupCleaning')),
      );
    }
    expect(_stateRequests(transport), isEmpty);
  });

  test('the capabilities list groupCleaning', () async {
    final (api, _) = await _bengleApi();
    final result = await api.get('capabilities');
    expect(result.body['capabilities'], contains('groupCleaning'));
  });

  test('the status is read on each call', () async {
    final (api, transport) = await _bengleApi();
    transport.queueMmrResponseRawSequence(BengleMmr.cleanStatus, [
      [1, 3, 2, 2, 184, 0, 0, 2],
      [1, 6, 0, 0, 20, 0, 0, 2],
    ]);

    final soak = await api.get('cleaning');
    final safeEnd = await api.get('cleaning');

    expect(soak.status, 200);
    expect(soak.body, {
      'run': 1,
      'stage': 3,
      'block': 2,
      'repeat': 2,
      'secondsLeft': 184,
      'result': 0,
      'safeToOpen': false,
      'rinseNecessary': true,
    });
    expect(safeEnd.body['stage'], 6);
  });

  test('a status read without a reply gives 504', () async {
    final (api, _) = await _bengleApi();
    expect((await api.get('cleaning')).status, 504);
  });

  for (final (run, request) in [('clean', 0x12), ('rinse', 0x1A)]) {
    test('the start of $run sends its request', () async {
      final (api, transport) = await _bengleApi();

      final result = await api.start(run);

      expect(result.status, 202);
      expect(result.body, {'requestSent': true});
      expect(_stateRequests(transport), [request]);
    });
  }

  test('a bad start body gives 400', () async {
    final (api, transport) = await _bengleApi();
    for (final body in ['{}', '{"run":"descale"}', '[]', 'no json']) {
      final result = await api.send('POST', 'cleaning/start', body);
      expect(result.status, 400, reason: body);
    }
    expect(_stateRequests(transport), isEmpty);
  });

  test('a second start gives 409 while the first one waits', () async {
    final (api, transport) = await _bengleApi();

    final results = await Future.wait([api.start('clean'), api.start('clean')]);

    expect(results.map((r) => r.status), [202, 409]);
    expect(_stateRequests(transport), [0x12]);
  });

  test('the start refusal of a Bengle without the cleaning support', () async {
    final (api, transport) = await _bengleApi(featureCaps: 0);
    transport.queueMmrResponseRaw(BengleMmr.startRefused, [3, 4, 25, 0]);

    final result = await api.get('start-refusal');

    expect(result.status, 200);
    expect(result.body, {'count': 3, 'requestedState': 4, 'reason': 25});
  });

  test('the start refusal gives 404 when no Bengle is connected', () async {
    for (final api in [await _api(), await _api(TestDe1())]) {
      expect((await api.get('start-refusal')).status, 404);
    }
  });

  test('rest_v1.yml describes the routes and the capability', () {
    final spec =
        loadYaml(File('assets/api/rest_v1.yml').readAsStringSync()) as YamlMap;
    final paths = spec['paths'] as YamlMap;
    for (final (path, method, success) in [
      ('cleaning', 'get', '200'),
      ('cleaning/start', 'post', '202'),
      ('start-refusal', 'get', '200'),
    ]) {
      final operation = paths['/api/v1/machine/$path'][method] as YamlMap;
      expect(operation['responses'].keys, contains(success), reason: path);
    }
    expect(
      File('assets/api/rest_v1.yml').readAsLinesSync().map((l) => l.trim()),
      contains('- groupCleaning'),
    );
  });
}
