import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/controllers/workflow_device_sync.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/mock_de1/mock_de1.dart';
import 'package:reaprime/src/services/webserver/workflow_handler.dart';
import 'package:shelf_plus/shelf_plus.dart';

import '../helpers/fake_ble_transport.dart';
import '../helpers/mock_device_discovery_service.dart';

class _BengleBackedDe1 extends MockDe1 {
  _BengleBackedDe1(this.bengle);

  final Bengle bengle;

  @override
  Future<void> setProfile(Profile profile) => bengle.setProfile(profile);
}

Map<String, dynamic> _bundledBestPractice() => jsonDecode(
  File('assets/defaultProfiles/best_practice.json').readAsStringSync(),
) as Map<String, dynamic>;

void main() {
  late FakeBleTransport transport;
  late Bengle bengle;
  late WorkflowController workflowController;
  late Handler handler;

  setUp(() async {
    transport = FakeBleTransport();
    addTearDown(transport.dispose);
    bengle = Bengle(transport: transport);
    transport.queueMmrResponseInt(MMRItem.calFlowEst, 100);
    transport.queueOnConnectResponses(v13Model: 128);
    transport.queuePaletteHydrationResponses();
    await bengle.onConnect();

    final deviceController = DeviceController([MockDeviceDiscoveryService()]);
    await deviceController.initialize();
    addTearDown(deviceController.dispose);
    final de1Controller = De1Controller(controller: deviceController);
    addTearDown(de1Controller.dispose);
    workflowController = WorkflowController();
    final sync = WorkflowDeviceSync(
      workflowController: workflowController,
      de1Controller: de1Controller,
    );
    addTearDown(sync.dispose);
    await de1Controller.connectToDe1(_BengleBackedDe1(bengle));
    await de1Controller.initSettled.firstWhere((g) => g != null);

    final app = Router().plus;
    WorkflowHandler(
      controller: workflowController,
      de1controller: de1Controller,
    ).addRoutes(app);
    handler = app.call;
  });

  Future<Map<String, dynamic>> send(String method, [Object? body]) async {
    final response = await handler(
      Request(
        method,
        Uri.parse('http://localhost/api/v1/workflow'),
        body: body == null ? null : jsonEncode(body),
        headers: {'content-type': 'application/json'},
      ),
    );
    expect(response.statusCode, 200);
    return jsonDecode(await response.readAsString()) as Map<String, dynamic>;
  }

  List<Uint8List> tailsFor(int stepCount) => transport.writes
      .where(
        (w) =>
            w.characteristicUUID == Endpoint.frameWrite.uuid &&
            w.data.length == 8 &&
            w.data[0] == stepCount,
      )
      .map((w) => w.data)
      .toList();

  Future<List<Uint8List>> waitForTails(int stepCount, int count) async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (tailsFor(stepCount).length < count &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return tailsFor(stepCount);
  }

  void expectNoKeyStored() {
    final stored = workflowController.currentWorkflow.toJson();
    expect(
      (stored['profile'] as Map<String, dynamic>).containsKey('de1_emulation'),
      isFalse,
    );
  }

  test('a complete profile with de1_emulation true gives 200, is stored '
      'without the key and uploads tail byte 2 = 0', () async {
    final native = _bundledBestPractice();
    final steps = (native['steps'] as List).length;
    final tailsBefore = tailsFor(steps).length;

    final body = await send('PUT', {
      'profile': {...native, 'de1_emulation': true},
    });
    final served = await send('GET');

    expect(body['profile'].containsKey('de1_emulation'), isFalse);
    expect(served['profile'].containsKey('de1_emulation'), isFalse);
    expectNoKeyStored();
    final tails = await waitForTails(steps, tailsBefore + 1);
    expect(tails.length, greaterThan(tailsBefore));
    expect(tails.last[3], 0);
  });

  for (final value in [true, false]) {
    test('a partial profile patch with de1_emulation $value gives 200 and '
        'stores no key', () async {
      final body = await send('PUT', {
        'profile': {'target_weight': 40.0, 'de1_emulation': value},
      });
      final served = await send('GET');

      expect(body['profile'].containsKey('de1_emulation'), isFalse);
      expect(served['profile'].containsKey('de1_emulation'), isFalse);
      expect(served['profile']['target_weight'], 40.0);
      expectNoKeyStored();
    });
  }
}
