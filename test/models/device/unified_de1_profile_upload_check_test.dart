import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/connection_error.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/controllers/workflow_device_sync.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/errors.dart';

import '../../helpers/mock_device_discovery_service.dart';
import '../../helpers/profile_upload_row_transport.dart';

Profile _profile() {
  final json = jsonDecode(
    File('assets/defaultProfiles/7g_basket.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  json['step_shaper'] = {
    'version': 2,
    'pump_curve': [
      {'pressure': 1.0, 'flow': 20.0},
      {'pressure': 3.0, 'flow': 12.0},
      {'pressure': 6.0, 'flow': 6.0},
      {'pressure': 9.0, 'flow': 5.0},
      {'pressure': 12.0, 'flow': 4.0},
    ],
    'flow_tau': 0.5,
    'flow_mode': 'both',
    'pressure_tau': 0.5,
    'pressure_mode': 'both',
    'pressure_ramp_tau': 1.0,
  };
  return Profile.fromJson(json);
}

ProfileUploadRowTransport _transport({int model = 128}) {
  final transport = ProfileUploadRowTransport()
    ..curveShaperProbeFlags = 0x02
    ..queuePaletteHydrationResponses()
    ..queueOnConnectResponses(v13Model: model, profileModeCaps: 0x7);
  addTearDown(transport.dispose);
  return transport;
}

Future<Bengle> _connect(ProfileUploadRowTransport transport) async {
  final bengle = Bengle(transport: transport);
  await bengle.onConnect();
  await transport.completeStepShaperConnectRead();
  return bengle;
}

class _SyncedMachine {
  _SyncedMachine(this.controller, this.errors, this.cleared);

  final De1Controller controller;
  final List<ConnectionError> errors;
  final Completer<void> cleared;
}

Future<_SyncedMachine> _connectSynced(
  ProfileUploadRowTransport transport,
) async {
  final devices = DeviceController([MockDeviceDiscoveryService()]);
  await devices.initialize();
  final controller = De1Controller(controller: devices);
  final bengle = Bengle(transport: transport);
  final workflow = WorkflowController();
  workflow.setWorkflow(workflow.currentWorkflow.copyWith(profile: _profile()));
  final machine = _SyncedMachine(controller, [], Completer<void>());
  final sync = WorkflowDeviceSync(
    workflowController: workflow,
    de1Controller: controller,
    retryDelays: const [Duration(milliseconds: 20)],
    onUploadError: machine.errors.add,
    onUploadErrorCleared: machine.cleared.complete,
  );
  addTearDown(sync.dispose);
  addTearDown(bengle.onDisconnect);
  await controller.connectToDe1(bengle);
  transport.emitNotification(Endpoint.stateInfo, [0x02, 0]);
  await transport.completeStepShaperConnectRead();
  return machine;
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('the condition did not come');
    await pumpEventQueue();
  }
}

void main() {
  test('a complete upload goes out one time with no warning', () async {
    final transport = _transport();
    final machine = await _connectSynced(transport);

    await _until(() => transport.rowReads == 2);
    await pumpEventQueue();

    expect(transport.uploads, 1);
    expect(transport.rowReads, 2);
    expect(machine.errors, isEmpty);
  });

  for (final (label, slot, state) in [
    ('step', 1, 4),
    ('extension frame', 35, 3),
    ('Step Shaper frame', 22, 3),
  ]) {
    test('a lost $label gets the whole profile sent '
        'again', () async {
      final transport = _transport()..loseSlotsOnce.add(slot);
      final machine = await _connectSynced(transport);
      await _until(() => machine.errors.isNotEmpty);
      final stateAtWarning = transport.row[1];

      await machine.cleared.future.timeout(const Duration(seconds: 5));

      expect(stateAtWarning, state);
      expect(transport.uploads, 2);
      expect(
        machine.errors.single.kind,
        ConnectionErrorKind.profileUploadFailed,
      );
    });
  }

  test('a lost header fails the upload and the next one goes out', () async {
    final transport = _transport();
    final bengle = await _connect(transport);
    await bengle.setProfile(_profile());
    final rowBefore = transport.row;
    final second = _profile().copyWith(title: 'second', tankTemperature: 21);
    transport.loseHeaderOnce = true;

    await expectLater(
      bengle.setProfile(second),
      throwsA(isA<ProfileUploadIncompleteException>()),
    );

    expect(transport.row, rowBefore);
    expect(transport.uploads, 1);
    await bengle.setProfile(second);
    expect(transport.uploads, 2);
  });

  test('no answer after the upload fails it and the same profile goes out '
      'again', () async {
    final transport = _transport()..unansweredRowRead = 2;
    final bengle = await _connect(transport);

    await expectLater(
      bengle.setProfile(_profile()),
      throwsA(isA<ProfileUploadIncompleteException>()),
    );
    await bengle.setProfile(_profile());

    expect(transport.uploads, 2);
  });

  test('firmware without the row gets one read', () async {
    final transport = _transport()
      ..servesRow = false
      ..loseSlotsOnce.add(1);
    final bengle = await _connect(transport);

    await bengle.setProfile(_profile());

    expect(transport.uploads, 1);
    expect(transport.rowReads, 1);
  });

  test('a DE1 gets no read', () async {
    final transport = _transport(model: 1);
    final de1 = UnifiedDe1(transport: transport);
    await de1.onConnect();
    final json = jsonDecode(
      File('assets/defaultProfiles/7g_basket.json').readAsStringSync(),
    ) as Map<String, dynamic>;

    await de1.setProfile(Profile.fromJson(json));

    expect(transport.uploads, 1);
    expect(transport.rowReads, 0);
  });

  test('a Stop goes out while the app waits for the second read', () async {
    final transport = _transport()..unansweredRowRead = 2;
    final machine = await _connectSynced(transport);
    await _until(() => transport.rowReads == 2);

    await machine.controller.requestMachineState(MachineState.idle);

    expect(
      transport.writes.last.characteristicUUID,
      Endpoint.requestedState.uuid,
    );
    expect(transport.writes.last.data.first, 0x02);
    expect(transport.uploads, 1);
    expect(machine.errors, isEmpty);
  });
}
