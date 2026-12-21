import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/data/step_shaper.dart';
import 'package:reaprime/src/models/device/de1_interface.dart';
import 'package:reaprime/src/models/device/impl/bengle/mock_bengle.dart';
import 'package:reaprime/src/models/device/impl/mock_de1/mock_de1.dart';
import 'package:reaprime/src/models/device/step_shaper_defaults.dart';
import 'package:reaprime/src/models/device/transport/serial_port.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf_plus/shelf_plus.dart';
import 'package:yaml/yaml.dart';

import '../../helpers/mock_device_discovery_service.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/step_shaper_defaults_fixtures.dart';
import '../../helpers/test_de1.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

const _path = '/api/v1/machine/stepShaperDefaults';

class _ReaderDe1 extends TestDe1 implements StepShaperDefaultsReader {
  _ReaderDe1(this.answers);

  final List<Future<StepShaperDefaults> Function()> answers;
  int reads = 0;

  @override
  Future<StepShaperDefaults> readStepShaperDefaults() => answers[reads++]();
}

class _FullQueueDe1 extends TestDe1 {
  int uploads = 0;

  @override
  Future<void> setProfile(Profile profile) {
    uploads++;
    return Future.error(const SerialGuardedWriteQueueFullException());
  }
}

Map<String, dynamic> _pressureProfile() => {
  'version': '2',
  'title': 'Pressure',
  'beverage_type': 'espresso',
  'steps': <dynamic>[
    {
      'name': 'pressure',
      'pump': 'pressure',
      'transition': 'fast',
      'volume': 100,
      'seconds': 30,
      'temperature': 93,
      'sensor': 'coffee',
      'pressure': 9.0,
    },
  ],
  'tank_temperature': 0.0,
  'target_weight': 36.0,
  'target_volume_count_start': 0,
};

void main() {
  late Handler handler;

  Future<void> wireWith(De1Interface? device) async {
    final deviceController = DeviceController([MockDeviceDiscoveryService()]);
    await deviceController.initialize();
    final controller = De1Controller(controller: deviceController);
    if (device != null) await controller.connectToDe1(device);
    final settingsController = SettingsController(MockSettingsService());
    await settingsController.loadSettings();
    final de1Handler = De1Handler(
      controller: controller,
      settingsController: settingsController,
      scaleController: TestScaleController(TestScale()),
      workflowController: WorkflowController(),
    );
    final app = Router().plus;
    de1Handler.addRoutes(app);
    handler = app.call;
  }

  Future<(int, Map<String, dynamic>)> get(String path) async {
    final response = await handler(
      Request('GET', Uri.parse('http://localhost$path')),
    );
    final body = jsonDecode(await response.readAsString());
    return (response.statusCode, body as Map<String, dynamic>);
  }

  group('GET /api/v1/machine/stepShaperDefaults', () {
    test(
      'answers 200 with version 2 and the decoded firmware default block',
      () async {
        final machine = _ReaderDe1([
          () async => StepShaperDefaults.fromRow(firmwareDefaultBlock),
        ]);
        await wireWith(machine);

        final (status, body) = await get(_path);

        expect(status, 200);
        expect(body, {
          'version': 2,
          'settings': StepShaper.fromBlockBytes(firmwareDefaultBlock).toJson(),
        });
        expect(body['settings']['pump_curve'], hasLength(8));
      },
    );

    test('answers 404 when the machine answered with no row', () async {
      await wireWith(
        _ReaderDe1([() async => const StepShaperDefaults.unsupported()]),
      );

      final (status, body) = await get(_path);

      expect(status, 404);
      expect(body, {'error': 'stepShaperDefaults not supported'});
    });

    test('answers 404 on a DE1', () async {
      await wireWith(MockDe1());

      final (status, body) = await get(_path);

      expect(status, 404);
      expect(body, {'error': 'stepShaperDefaults not supported'});
    });

    test('with no machine, answers as GET /machine/pistonPurge does', () async {
      await wireWith(null);

      final (status, body) = await get(_path);
      final (purgeStatus, purgeBody) = await get('/api/v1/machine/pistonPurge');

      expect(status, isNot(404));
      expect(status, purgeStatus);
      expect(body, purgeBody);
    });

    test('a read that times out answers 504, and the next request reads '
        'again', () async {
      final machine = _ReaderDe1([
        () => Future.error(
          const MmrTimeoutException(
            'curveShaperDefaults+0',
            Duration(seconds: 1),
          ),
        ),
        () async => StepShaperDefaults.fromRow(zeroDefaultBlock),
      ]);
      await wireWith(machine);

      final (failed, _) = await get(_path);
      final (status, body) = await get(_path);

      expect(failed, 504);
      expect(status, 200);
      expect(body['settings']['pump_curve'], isEmpty);
      expect(machine.reads, 2);
    });

    test('a full serial write queue answers 503, and the next request reads '
        'again', () async {
      final machine = _ReaderDe1([
        () => Future.error(const SerialGuardedWriteQueueFullException()),
        () async => StepShaperDefaults.fromRow(zeroDefaultBlock),
      ]);
      await wireWith(machine);

      final (failed, failedBody) = await get(_path);
      final (status, _) = await get(_path);

      expect(failed, 503);
      expect(failedBody['error'], 'Machine write queue is full');
      expect(status, 200);
      expect(machine.reads, 2);
    });

    test('a simulated Bengle answers the firmware default block', () async {
      await wireWith(MockBengle());

      final (status, body) = await get(_path);

      expect(status, 200);
      expect(
        body['settings'],
        StepShaper.fromBlockBytes(firmwareDefaultBlock).toJson(),
      );
    });
  });

  group('POST /api/v1/machine/profile', () {
    test('a full serial write queue answers 503', () async {
      final machine = _FullQueueDe1();
      await wireWith(machine);

      final response = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/v1/machine/profile'),
          body: jsonEncode(_pressureProfile()),
          headers: {HttpHeaders.contentTypeHeader: 'application/json'},
        ),
      );
      final body =
          jsonDecode(await response.readAsString()) as Map<String, dynamic>;

      expect(machine.uploads, 1);
      expect(response.statusCode, 503);
      expect(body['error'], 'Machine write queue is full');
      expect(body['message'], contains('SerialGuardedWriteQueueFullException'));
      expect(body.containsKey('st'), isFalse);
    });
  });

  test('rest_v1.yml documents the route and its answers', () {
    final spec =
        loadYaml(File('assets/api/rest_v1.yml').readAsStringSync()) as YamlMap;
    final operation = (spec['paths'] as YamlMap)[_path] as YamlMap;
    expect(operation.keys, ['get']);
    final responses = operation['get']['responses'] as YamlMap;
    expect(responses.keys, containsAll(['200', '404', '500', '504']));
    final schema = responses['200']['content']['application/json']['schema'];
    expect(schema['required'], ['version', 'settings']);
    expect(schema['properties']['version']['enum'], [2]);
    expect(
      schema['properties']['settings'][r'$ref'],
      '#/components/schemas/StepShaper',
    );
    final notFound = responses['404']['content']['application/json']['schema'];
    expect(notFound['properties']['error']['enum'], [
      'stepShaperDefaults not supported',
    ]);
  });
}
