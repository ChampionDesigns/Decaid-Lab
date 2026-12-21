import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/controllers/workflow_device_sync.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/mock_de1/mock_de1.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf_plus/shelf_plus.dart';

import '../../helpers/fake_ble_transport.dart';
import '../../helpers/mock_device_discovery_service.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/step_shaper_machine_transport.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

const _blockSlots = [21, 22, 23, 24];
const _curveShaperLatched = 0x00803974;

enum _ProbeReply { none, malformed, unknownAddress, flags }

class _ProbeTransport extends StepShaperMachineTransport {
  _ProbeReply probe = _ProbeReply.none;
  int probeFlags = 0;

  List<FakeBleWrite> get probeReads => writes
      .where(
        (w) =>
            w.characteristicUUID == Endpoint.readFromMMR.uuid &&
            w.data.length >= 4 &&
            w.data[0] == 0 &&
            (w.data[1] << 16 | w.data[2] << 8 | w.data[3]) ==
                (_curveShaperLatched & 0xFFFFFF),
      )
      .toList();

  Iterable<FakeBleWrite> get frames =>
      writes.where((w) => w.characteristicUUID == Endpoint.frameWrite.uuid);

  Iterable<FakeBleWrite> get headers =>
      writes.where((w) => w.characteristicUUID == Endpoint.headerWrite.uuid);

  List<int> get slotWrites => [
    for (final w in frames)
      if (_blockSlots.contains(w.data[0])) w.data[0],
  ];

  @override
  Future<void> write(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    bool withResponse = true,
    Duration? timeout,
  }) async {
    await super.write(
      serviceUUID,
      characteristicUUID,
      data,
      withResponse: withResponse,
      timeout: timeout,
    );
    if (characteristicUUID != Endpoint.readFromMMR.uuid ||
        data.length < 4 ||
        data[0] != 0 ||
        (data[1] << 16 | data[2] << 8 | data[3]) !=
            (_curveShaperLatched & 0xFFFFFF)) {
      return;
    }
    final reply = Uint8List(20)..setRange(1, 4, data.sublist(1, 4));
    switch (probe) {
      case _ProbeReply.none:
        return;
      case _ProbeReply.malformed:
        reply[7] = 0x02;
      case _ProbeReply.unknownAddress:
        reply[0] = 4;
      case _ProbeReply.flags:
        reply
          ..[0] = 4
          ..[7] = probeFlags;
    }
    final cb = subscribers[Endpoint.readFromMMR.uuid];
    if (cb != null) scheduleMicrotask(() => cb(reply));
  }
}

class _BengleBackedDe1 extends MockDe1 {
  _BengleBackedDe1(this.bengle);

  final Bengle bengle;
  int setProfileCalls = 0;
  int setProfileDone = 0;

  @override
  Future<void> setProfile(Profile profile) async {
    setProfileCalls++;
    await bengle.setProfile(profile);
    setProfileDone++;
  }
}

Map<String, dynamic> _shapedProfileJson() =>
    (jsonDecode(
        File('assets/defaultProfiles/7g_basket.json').readAsStringSync(),
      ) as Map<String, dynamic>)
      ..['step_shaper'] = {
        'pump_curve': [
          {'pressure': 1.0, 'flow': 20.0},
          {'pressure': 3.0, 'flow': 12.0},
        ],
        'flow_tau': 0.5,
        'pressure_tau': 0.5,
      };

Profile _shapedProfile() => Profile.fromJson(_shapedProfileJson());

Future<void> _until(bool Function() ok) async {
  for (var i = 0; i < 500 && !ok(); i++) {
    // real-time-test: the probe and the sync retry run on real timers; the poll is bounded to 500 attempts of 10ms
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late _ProbeTransport transport;
  late _BengleBackedDe1 de1;
  late De1Controller controller;
  late List<LogRecord> stepShaperWarnings;

  setUp(() async {
    stepShaperWarnings = [];
    Logger.root.level = Level.ALL;
    final logs = Logger.root.onRecord.listen((r) {
      if (r.level >= Level.WARNING && r.message.contains('Step Shaper')) {
        stepShaperWarnings.add(r);
      }
    });
    addTearDown(logs.cancel);

    transport = _ProbeTransport();
    addTearDown(transport.dispose);
    transport.queuePaletteHydrationResponses();
    transport.queueOnConnectResponses(v13Model: 128, profileModeCaps: 0x7);
    final bengle = Bengle(transport: transport);
    await bengle.onConnect();
    await transport.completeStepShaperConnectRead();
    transport.writes.clear();

    final devices = DeviceController([MockDeviceDiscoveryService()]);
    await devices.initialize();
    addTearDown(devices.dispose);
    controller = De1Controller(controller: devices);
    addTearDown(controller.dispose);
    de1 = _BengleBackedDe1(bengle);
    await controller.connectToDe1(de1);
    await controller.initSettled.firstWhere((generation) => generation != null);
  });

  group('a failed Step Shaper probe through WorkflowDeviceSync', () {
    late WorkflowController workflow;
    late WorkflowDeviceSync sync;

    setUp(() async {
      workflow = WorkflowController();
      sync = WorkflowDeviceSync(
        workflowController: workflow,
        de1Controller: controller,
        retryDelays: const [Duration(milliseconds: 50)],
      );
      addTearDown(sync.dispose);
      await _until(() => de1.setProfileDone >= 1);
      expect(de1.setProfileDone, 1, reason: 'the start workflow profile');
      transport.writes.clear();
      de1
        ..setProfileCalls = 0
        ..setProfileDone = 0;
    });

    for (final (label, failure) in [
      ('no reply', _ProbeReply.none),
      ('a malformed reply', _ProbeReply.malformed),
    ]) {
      test('$label writes nothing; the retry writes the steps and slots '
          '21-24 after the probe answers', () async {
        transport.probe = failure;
        final profile = _shapedProfile();

        workflow.setWorkflow(
          workflow.currentWorkflow.copyWith(profile: profile),
        );
        await _until(() => transport.probeReads.isNotEmpty);
        await _until(() => de1.setProfileCalls >= 1);
        // real-time-test: waits past the real 1s Step Shaper probe timeout
        await Future<void>.delayed(const Duration(milliseconds: 1200));

        expect(de1.setProfileDone, 0);
        expect(transport.headers, isEmpty);
        expect(transport.frames, isEmpty);
        expect(controller.connectedDe1OrNull, same(de1));

        transport
          ..probe = _ProbeReply.flags
          ..probeFlags = 0x02;
        await _until(() => de1.setProfileDone >= 1);

        expect(de1.setProfileDone, 1);
        expect(transport.headers, hasLength(1));
        expect(
          transport.frames.where((w) => w.data[0] < profile.steps.length),
          hasLength(profile.steps.length),
        );
        expect(transport.slotWrites, _blockSlots);
        expect(controller.connectedDe1OrNull, same(de1));
      });
    }

    for (final (label, reply) in [
      ('a clear version 2 bit', _ProbeReply.flags),
      ('the unknown-address reply (Len 4, zeros)', _ProbeReply.unknownAddress),
    ]) {
      test('$label uploads the steps once with no slots; the same profile '
          'again sends nothing', () async {
        transport
          ..probe = reply
          ..probeFlags = 0x00;
        final profile = _shapedProfile();

        workflow.setWorkflow(
          workflow.currentWorkflow.copyWith(profile: profile),
        );
        await _until(() => de1.setProfileDone >= 1);

        expect(transport.headers, hasLength(1));
        expect(
          transport.frames.where((w) => w.data[0] < profile.steps.length),
          hasLength(profile.steps.length),
        );
        expect(transport.slotWrites, isEmpty);
        expect(stepShaperWarnings, hasLength(1));

        final calls = de1.setProfileCalls;
        transport
          ..probe = _ProbeReply.flags
          ..probeFlags = 0x02
          ..writes.clear();
        workflow.setWorkflow(
          workflow.currentWorkflow.copyWith(profile: _shapedProfile()),
        );
        // real-time-test: absence check; no upload may start on real timers in this window
        await Future<void>.delayed(const Duration(milliseconds: 300));

        expect(de1.setProfileCalls, calls);
        expect(transport.writes, isEmpty);
        expect(stepShaperWarnings, hasLength(1));
      });
    }
  });

  group('a failed Step Shaper probe through setProfile', () {
    test('no reply throws MmrTimeoutException before any write', () async {
      await expectLater(
        controller.runDeviceWrite((d) => d.setProfile(_shapedProfile())),
        throwsA(isA<MmrTimeoutException>()),
      );

      expect(transport.probeReads, hasLength(1));
      expect(transport.headers, isEmpty);
      expect(transport.frames, isEmpty);
      expect(controller.connectedDe1OrNull, same(de1));
    });

    test('a malformed reply throws StateError before any write', () async {
      transport.probe = _ProbeReply.malformed;

      await expectLater(
        controller.runDeviceWrite((d) => d.setProfile(_shapedProfile())),
        throwsA(isA<StateError>()),
      );

      expect(transport.headers, isEmpty);
      expect(transport.frames, isEmpty);
      expect(controller.connectedDe1OrNull, same(de1));
    });

    test('POST /api/v1/machine/profile answers 500 and writes nothing when '
        'the probe has no reply', () async {
      final settingsController = SettingsController(MockSettingsService());
      await settingsController.loadSettings();
      final app = Router().plus;
      De1Handler(
        controller: controller,
        settingsController: settingsController,
        scaleController: TestScaleController(TestScale()),
        workflowController: WorkflowController(),
      ).addRoutes(app);

      final response = await app.call(
        Request(
          'POST',
          Uri.parse('http://localhost/api/v1/machine/profile'),
          body: jsonEncode(_shapedProfileJson()),
          headers: {HttpHeaders.contentTypeHeader: 'application/json'},
        ),
      );

      expect(response.statusCode, 500);
      expect(
        jsonDecode(await response.readAsString())['error'],
        contains('MmrTimeoutException'),
      );
      expect(transport.headers, isEmpty);
      expect(transport.frames, isEmpty);
      expect(controller.connectedDe1OrNull, same(de1));
    });
  });
}
