import 'dart:convert';
import 'dart:io';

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
import 'package:reaprime/src/models/device/scale_calibration.dart';
import 'package:reaprime/src/models/device/impl/mock_de1/mock_de1.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf_plus/shelf_plus.dart';

import '../../helpers/fake_ble_transport.dart';
import '../../helpers/mock_device_discovery_service.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

int _stepWord(ScaleCalibrationStep step, {int status = 0xFF}) =>
    (step.wireValue << 24) | status;

void main() {
  late Handler handler;
  late De1Controller controller;
  late SettingsController settingsController;
  late TestScaleController scaleController;

  Future<void> wireWith(De1Interface? device) async {
    final deviceController = DeviceController([MockDeviceDiscoveryService()]);
    await deviceController.initialize();
    controller = De1Controller(controller: deviceController);
    if (device != null) {
      await controller.connectToDe1(device);
    }

    final mockSettings = MockSettingsService();
    settingsController = SettingsController(mockSettings);
    await settingsController.loadSettings();

    final testScale = TestScale();
    scaleController = TestScaleController(testScale);

    final de1Handler = De1Handler(
      controller: controller,
      settingsController: settingsController,
      scaleController: scaleController,
      workflowController: WorkflowController(),
    );
    final app = Router().plus;
    de1Handler.addRoutes(app);
    handler = app.call;
  }

  Future<Response> get(String path) async =>
      await handler(Request('GET', Uri.parse('http://localhost$path')));

  Future<Response> put(String path, Object body) async => await handler(
    Request(
      'PUT',
      Uri.parse('http://localhost$path'),
      body: jsonEncode(body),
      headers: {HttpHeaders.contentTypeHeader: 'application/json'},
    ),
  );

  group('scaleCalibration capability discovery', () {
    test(
      'lists scaleCalibration when a current-firmware Bengle is connected',
      () async {
        await wireWith(MockBengle());
        final res = await get('/api/v1/machine/capabilities');
        final body = jsonDecode(await res.readAsString());
        expect(body['capabilities'], contains('scaleCalibration'));
      },
    );

    test('does not list scaleCalibration on plain DE1', () async {
      await wireWith(MockDe1());
      final res = await get('/api/v1/machine/capabilities');
      final body = jsonDecode(await res.readAsString());
      expect(body['capabilities'], isNot(contains('scaleCalibration')));
    });
  });

  group('GET /api/v1/machine/scaleCalibration', () {
    test('returns the decoded state for a Bengle', () async {
      await wireWith(MockBengle());
      final res = await get('/api/v1/machine/scaleCalibration');
      expect(res.statusCode, 200);
      final body = jsonDecode(await res.readAsString());
      expect(body['step'], 'idle');
      expect(body['detectedCell'], 'none');
      expect(body['status'], 'none');
    });

    test('404 on plain DE1', () async {
      await wireWith(MockDe1());
      final res = await get('/api/v1/machine/scaleCalibration');
      expect(res.statusCode, 404);
    });
  });

  group('PUT /api/v1/machine/scaleCalibration', () {
    test('accepts a zero command', () async {
      await wireWith(MockBengle());
      final res = await put('/api/v1/machine/scaleCalibration', {
        'command': 'zero',
      });
      expect(res.statusCode, 202);
      final body = jsonDecode(await res.readAsString());
      expect(body['status'], 'accepted');
      expect(body['state']['step'], 'zeroing');
    });

    test('accepts a latch command with a fractional weight', () async {
      await wireWith(MockBengle());
      final res = await put('/api/v1/machine/scaleCalibration', {
        'command': 'latch',
        'weightGrams': 45.5,
      });
      expect(res.statusCode, 202);
      final body = jsonDecode(await res.readAsString());
      expect(body['state']['step'], 'calLatch');
    });

    test('accepts abort', () async {
      await wireWith(MockBengle());
      final res = await put('/api/v1/machine/scaleCalibration', {
        'command': 'abort',
      });
      expect(res.statusCode, 202);
    });

    test('rejects unknown commands at 400', () async {
      await wireWith(MockBengle());
      final res = await put('/api/v1/machine/scaleCalibration', {
        'command': 'left',
      });
      expect(res.statusCode, 400);
    });

    test('rejects latch without weightGrams at 400', () async {
      await wireWith(MockBengle());
      final res = await put('/api/v1/machine/scaleCalibration', {
        'command': 'latch',
      });
      expect(res.statusCode, 400);
    });

    test('rejects out-of-range weightGrams at 400', () async {
      await wireWith(MockBengle());
      final res = await put('/api/v1/machine/scaleCalibration', {
        'command': 'latch',
        'weightGrams': 20000,
      });
      expect(res.statusCode, 400);
    });

    test('404 on plain DE1', () async {
      await wireWith(MockDe1());
      final res = await put('/api/v1/machine/scaleCalibration', {
        'command': 'zero',
      });
      expect(res.statusCode, 404);
    });
  });

  group('PUT /api/v1/machine/scaleCalibration on a Bengle over the wire', () {
    late FakeBleTransport transport;
    const path = '/api/v1/machine/scaleCalibration';

    Future<void> connectBengle({int stateByte = 0x02}) async {
      transport = FakeBleTransport();
      transport.queueOnConnectResponses(v13Model: 128);
      transport.queuePaletteHydrationResponses();
      await wireWith(Bengle(transport: transport));
      await transport.completeNativeShapeConnectRead();
      addTearDown(() async {
        await controller.dispose();
        await transport.dispose();
      });
      transport.queueMmrResponseWords(MMRItem.targetSteamFlow, [150]);
      for (final item in [
        MMRItem.hotWaterFlowRate,
        MMRItem.flushFlowRate,
        MMRItem.flushTimeout,
        MMRItem.flushTemp,
      ]) {
        transport.queueMmrResponseInt(item, 40);
      }
      transport.emitNotification(Endpoint.stateInfo, [stateByte, 0]);
      await pumpEventQueue();
      transport.writes.clear();
    }

    List<int> mmrWriteAddresses() => transport.writes
        .where((w) => w.characteristicUUID == Endpoint.writeToMMR.uuid)
        .map((w) => (w.data[1] << 16) | (w.data[2] << 8) | w.data[3])
        .toList();

    int low24(int address) => address & 0xFFFFFF;

    test('zero is 202 with step zeroing when the firmware starts it on the '
        'next loop', () async {
      await connectBengle();
      final idle = _stepWord(ScaleCalibrationStep.idle);
      final zeroing = _stepWord(ScaleCalibrationStep.zeroing);
      transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [
        idle,
        idle,
        zeroing,
        zeroing,
      ]);

      final res = await put(path, {'command': 'zero'});

      expect(res.statusCode, 202);
      final body = jsonDecode(await res.readAsString());
      expect(body['status'], 'accepted');
      expect(body['state']['step'], 'zeroing');
    });

    test('latch from complete is 202 with step calLatch when the firmware '
        'starts it on the next loop', () async {
      await connectBengle();
      final complete = _stepWord(ScaleCalibrationStep.complete);
      final latch = _stepWord(ScaleCalibrationStep.calLatch);
      transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [
        complete,
        complete,
        latch,
        latch,
      ]);

      final res = await put(path, {'command': 'latch', 'weightGrams': 200});

      expect(res.statusCode, 202);
      final body = jsonDecode(await res.readAsString());
      expect(body['state']['step'], 'calLatch');
    });

    test('a start the firmware ignores is 409 notStarted', () async {
      await connectBengle();
      transport.queueMmrResponseIntSequence(
        BengleMmr.scaleCalState,
        List.filled(60, _stepWord(ScaleCalibrationStep.complete)),
      );

      final res = await put(path, {'command': 'zero'});

      expect(res.statusCode, 409);
      final body = jsonDecode(await res.readAsString());
      expect(body['status'], 'rejected');
      expect(body['reason'], 'notStarted');
      expect(body['state']['step'], 'complete');
      expect(mmrWriteAddresses(), [low24(BengleMmr.scaleCalCmd.address)]);
    });

    for (final (label, stateByte) in [('sleeping', 0x00), ('espresso', 0x04)]) {
      test('a start while $label is 409 notReady and writes nothing', () async {
        await connectBengle(stateByte: stateByte);
        transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [
          _stepWord(ScaleCalibrationStep.idle),
          _stepWord(ScaleCalibrationStep.idle),
        ]);

        final zero = await put(path, {'command': 'zero'});
        final latch = await put(path, {'command': 'latch', 'weightGrams': 200});

        for (final res in [zero, latch]) {
          expect(res.statusCode, 409);
          final body = jsonDecode(await res.readAsString());
          expect(body['reason'], 'notReady');
        }
        expect(mmrWriteAddresses(), isEmpty);
      });
    }

    test('abort is 202 when a later read shows idle', () async {
      await connectBengle();
      final zeroing = _stepWord(ScaleCalibrationStep.zeroing);
      final idle = _stepWord(ScaleCalibrationStep.idle);
      transport.queueMmrResponseIntSequence(BengleMmr.scaleCalState, [
        zeroing,
        zeroing,
        idle,
        idle,
      ]);

      final res = await put(path, {'command': 'abort'});

      expect(res.statusCode, 202);
      final body = jsonDecode(await res.readAsString());
      expect(body['state']['step'], 'idle');
    });
  });

  group('PUT /api/v1/machine/scaleCalibration on a simulated Bengle', () {
    test(
      'a start while sleeping is 409 notReady and the step stays idle',
      () async {
        final bengle = MockBengle();
        await wireWith(bengle);
        await bengle.requestState(MachineState.sleeping);

        final res = await put('/api/v1/machine/scaleCalibration', {
          'command': 'zero',
        });

        expect(res.statusCode, 409);
        final body = jsonDecode(await res.readAsString());
        expect(body['reason'], 'notReady');
        expect(body['state']['step'], 'idle');
      },
    );
  });
}
