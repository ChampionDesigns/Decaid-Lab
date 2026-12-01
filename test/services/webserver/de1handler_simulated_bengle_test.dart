import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/device/impl/bengle/mock_bengle.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf_plus/shelf_plus.dart';

import '../../helpers/memory_machine_settings_store.dart';
import '../../helpers/mock_device_discovery_service.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

void main() {
  late Handler handler;
  late MockBengle bengle;

  setUp(() async {
    final deviceController = DeviceController([MockDeviceDiscoveryService()]);
    await deviceController.initialize();
    final controller = De1Controller(
      controller: deviceController,
      machineSettings: MemoryMachineSettingsStore(),
    );
    bengle = MockBengle();
    await controller.connectToDe1(bengle);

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
  });

  tearDown(() async {
    await bengle.onDisconnect();
  });

  Future<Map<String, dynamic>> getJson(String path) async {
    final res = await handler(
      Request('GET', Uri.parse('http://localhost$path')),
    );
    expect(res.statusCode, 200, reason: path);
    return jsonDecode(await res.readAsString()) as Map<String, dynamic>;
  }

  Future<int> post(String path, Object body) async {
    final res = await handler(
      Request(
        'POST',
        Uri.parse('http://localhost$path'),
        body: jsonEncode(body),
        headers: {HttpHeaders.contentTypeHeader: 'application/json'},
      ),
    );
    return res.statusCode;
  }

  test('a posted refill level reads back on GET waterLevels', () async {
    expect(await post('/api/v1/machine/waterLevels', {'refillLevel': 12}), 202);
    final levels = await getJson('/api/v1/machine/waterLevels');
    expect(levels['refillLevel'], 12);
  });

  test('a posted tank temperature reads back on GET settings', () async {
    expect(await post('/api/v1/machine/settings', {'tankTemp': 37}), 202);
    final settings = await getJson('/api/v1/machine/settings');
    expect(settings['tankTemp'], 37);
  });

  test('posted flush settings read back on GET settings', () async {
    expect(
      await post('/api/v1/machine/settings', {
        'flushTemp': 88.0,
        'flushTimeout': 6.0,
      }),
      202,
    );
    final settings = await getJson('/api/v1/machine/settings');
    expect(settings['flushTemp'], 88.0);
    expect(settings['flushTimeout'], 6.0);
  });

  test('the measured voltage agrees with the heater voltage setting', () async {
    final info = await getJson('/api/v1/machine/info');
    final advanced = await getJson('/api/v1/machine/settings/advanced');
    expect(info['extra']['voltage'], advanced['heaterVoltage']);
  });
}
