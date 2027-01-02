import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/controllers/workflow_device_sync.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf_plus/shelf_plus.dart';

import '../../helpers/mock_device_discovery_service.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/profile_upload_transport.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

Profile _profile(double pressure) => Profile(
  version: '2',
  title: 'Pressure $pressure',
  notes: '',
  author: 'test',
  beverageType: BeverageType.espresso,
  steps: [
    ProfileStepPressure(
      name: 'pour',
      pressure: pressure,
      seconds: 30,
      temperature: 92,
      sensor: TemperatureSensor.coffee,
      transition: TransitionType.fast,
      volume: 0,
    ),
  ],
  targetVolumeCountStart: 0,
  tankTemperature: 0,
);

void main() {
  late ProfileUploadBleTransport transport;
  late WorkflowController workflow;
  late Handler handler;

  Future<void> settle() => pumpEventQueue(times: 200);

  Future<void> report(De1StateEnum state, De1SubState substate) {
    transport.emitNotification(
      Endpoint.stateInfo,
      Uint8List.fromList([state.hexValue, substate.hexValue]),
    );
    return settle();
  }

  Future<List<Object?>> post(Map<String, dynamic> profile) async {
    final response = await handler(
      Request(
        'POST',
        Uri.parse('http://localhost/api/v1/machine/profile'),
        body: jsonEncode(profile),
        headers: {'content-type': 'application/json'},
      ),
    );
    return [response.statusCode, jsonDecode(await response.readAsString())];
  }

  List<int> uploadedPressures() => [
    for (final payload in bleProfilePayloads(transport))
      if (payload.kind == ProfilePayloadKind.frame && payload.bytes.first == 0)
        payload.bytes[2] ~/ 16,
  ];

  const held = [
    200,
    {'held': true},
  ];

  setUp(() async {
    final deviceController = DeviceController([MockDeviceDiscoveryService()]);
    await deviceController.initialize();
    addTearDown(deviceController.dispose);
    final controller = De1Controller(controller: deviceController);
    addTearDown(controller.dispose);
    workflow = WorkflowController()..updateWorkflow(profile: _profile(3));
    final sync = WorkflowDeviceSync(
      workflowController: workflow,
      de1Controller: controller,
    );
    addTearDown(sync.dispose);
    transport = ProfileUploadBleTransport()..queueDeviceInitResponses();
    addTearDown(transport.dispose);
    final firstUpload = awaitProfileEnd(transport.profilePayloads, 1);
    await controller.connectToDe1(UnifiedDe1(transport: transport));
    await firstUpload;
    await settle();

    final settings = SettingsController(MockSettingsService());
    await settings.loadSettings();
    final app = Router().plus;
    De1Handler(
      controller: controller,
      settingsController: settings,
      scaleController: TestScaleController(TestScale()),
      workflowController: workflow,
      workflowDeviceSync: sync,
    ).addRoutes(app);
    handler = app.call;
    transport.writes.clear();
  });

  Future<void> endPour() async {
    final uploaded = awaitProfileEnd(transport.profilePayloads, 1);
    await report(De1StateEnum.espresso, De1SubState.end);
    await uploaded;
    await report(De1StateEnum.idle, De1SubState.noState);
  }

  test('a profile posted in a pour is held and goes out one time after the '
      'pour', () async {
    await report(De1StateEnum.espresso, De1SubState.pour);

    expect(await post(_profile(6).toJson()), held);
    await settle();
    expect(uploadedPressures(), isEmpty);

    await endPour();
    expect(uploadedPressures(), [6]);
  });

  test('a posted profile and the same workflow profile give one '
      'upload', () async {
    await report(De1StateEnum.espresso, De1SubState.pour);

    expect(await post(_profile(6).toJson()), held);
    workflow.updateWorkflow(profile: _profile(6));

    await endPour();
    expect(uploadedPressures(), [6]);
  });

  test('the newest profile of the workflow and the route goes out', () async {
    await report(De1StateEnum.espresso, De1SubState.pour);
    workflow.updateWorkflow(profile: _profile(5));
    expect(await post(_profile(6).toJson()), held);
    await endPour();
    expect(uploadedPressures(), [6]);

    await report(De1StateEnum.espresso, De1SubState.pour);
    expect(await post(_profile(7).toJson()), held);
    workflow.updateWorkflow(profile: _profile(8));
    await endPour();
    expect(uploadedPressures(), [6, 8]);
  });

  test('a workflow change that keeps its profile does not replace the posted '
      'profile', () async {
    await report(De1StateEnum.espresso, De1SubState.pour);
    expect(await post(_profile(6).toJson()), held);
    workflow.setWorkflow(workflow.currentWorkflow.copyWith(name: 'Renamed'));
    await endPour();
    workflow.setWorkflow(workflow.currentWorkflow.copyWith(name: 'Again'));
    await settle();

    expect(uploadedPressures(), [6]);
  });

  test('the workflow profile posted in a shot goes out when the machine has '
      'another posted profile', () async {
    expect(await post(_profile(6).toJson()), [200, null]);
    await report(De1StateEnum.espresso, De1SubState.pour);
    expect(await post(_profile(3).toJson()), held);

    await endPour();
    expect(uploadedPressures(), [6, 3]);
  });

  test('a profile that the machine already has is not held', () async {
    expect(await post(_profile(6).toJson()), [200, null]);
    await report(De1StateEnum.espresso, De1SubState.pour);

    expect(await post(_profile(6).toJson()), [200, null]);

    await report(De1StateEnum.idle, De1SubState.noState);
    expect(uploadedPressures(), [6]);
  });

  test('a profile that the machine can never take gets 400 in a '
      'pour', () async {
    await report(De1StateEnum.espresso, De1SubState.pour);
    final hold = _profile(6).toJson();
    (hold['steps'] as List).add({
      ...(hold['steps'] as List).first as Map<String, dynamic>,
      'transition': 'hold',
    });

    final answer = await post(hold);

    expect(answer.first, 400);
    expect((answer.last as Map)['error'], 'Unsupported profile');
    await report(De1StateEnum.idle, De1SubState.noState);
    expect(uploadedPressures(), isEmpty);
  });
}
