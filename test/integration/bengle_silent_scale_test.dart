import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show GlobalKey, NavigatorState;
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/auxiliary_scale_registry.dart';
import 'package:reaprime/src/controllers/connection_manager.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/de1_state_manager.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/persistence_controller.dart';
import 'package:reaprime/src/controllers/scale_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/data/shot_record.dart';
import 'package:reaprime/src/models/data/shot_state_event.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle_virtual_scale.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/gateway_mode.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_plus/shelf_plus.dart';
import 'package:web_socket_channel/io.dart';

import '../helpers/mock_device_discovery_service.dart';
import '../helpers/mock_settings_service.dart';
import '../helpers/profile_upload_row_transport.dart';
import '../helpers/shot_event_storage.dart';

const _heating = 0x02;
const _pouring = 0x05;
const _ended = 0x06;
const _noFreshScaleData = 0x08;

Uint8List _sample(double weight, {bool stale = false}) {
  final bytes = ByteData(28)
    ..setUint16(2, 100)
    ..setUint16(6, 200)
    ..setInt16(20, (weight * 16).round())
    ..setUint8(27, stale ? _noFreshScaleData : 0);
  return bytes.buffer.asUint8List();
}

Profile _profileWithStepWeight(double weight) {
  final json = jsonDecode(
    File('assets/defaultProfiles/7g_basket.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final step = (json['steps'] as List).first as Map<String, dynamic>;
  json['steps'] = [
    {...step, 'weight': weight},
    {...step, 'weight': 0},
  ];
  json['target_volume_count_start'] = 0;
  return Profile.fromJson(json);
}

class _Bench {
  _Bench._();

  final transport = ProfileUploadRowTransport();
  final scaleController = ScaleController();
  final workflowController = WorkflowController();
  final storage = ShotEventStorage();
  final events = <ShotStateEvent>[];
  late final De1Controller de1Controller;
  late final Bengle bengle;
  late final SettingsController settingsController;

  static Future<_Bench> start({bool blockOnNoScale = false}) async {
    final bench = _Bench._();
    final devices = DeviceController([MockDeviceDiscoveryService()]);
    await devices.initialize();
    bench.de1Controller = De1Controller(controller: devices);
    bench.transport
      ..queuePaletteHydrationResponses()
      ..queueOnConnectResponses(v13Model: 128);
    bench.bengle = Bengle(transport: bench.transport);
    await bench.de1Controller.connectToDe1(bench.bengle);
    await bench.transport.completeStepShaperConnectRead();
    await bench.scaleController.connectToScale(
      BengleVirtualScale(bench.bengle),
    );

    final settingsService = MockSettingsService();
    await settingsService.updateGatewayMode(GatewayMode.tracking);
    await settingsService.setBlockOnNoScale(blockOnNoScale);
    bench.settingsController = SettingsController(settingsService);
    await bench.settingsController.loadSettings();
    final manager = De1StateManager(
      de1Controller: bench.de1Controller,
      scaleController: bench.scaleController,
      workflowController: bench.workflowController,
      persistenceController: PersistenceController(
        storageService: bench.storage,
      ),
      settingsController: bench.settingsController,
      connectionManager: ConnectionManager(
        deviceScanner: devices,
        de1Controller: bench.de1Controller,
        scaleController: bench.scaleController,
        settingsController: bench.settingsController,
      ),
      navigatorKey: GlobalKey<NavigatorState>(),
    );
    final subscription = bench.de1Controller.shotState.listen(bench.events.add);
    addTearDown(() async {
      await subscription.cancel();
      manager.dispose();
      bench.scaleController.dispose();
      await bench.bengle.dispose();
    });
    return bench;
  }

  Future<void> state(int state, int substate) async {
    transport.emitNotification(Endpoint.stateInfo, [state, substate]);
    await pumpEventQueue();
  }

  Future<void> sample(double weight, {bool stale = false}) async {
    transport.emitNotification(
      Endpoint.bengleShotSample,
      _sample(weight, stale: stale),
    );
    await pumpEventQueue();
  }

  Future<void> preheat() => state(De1StateEnum.espresso.hexValue, _heating);

  Future<void> pour() => state(De1StateEnum.espresso.hexValue, _pouring);

  Future<void> end() => state(De1StateEnum.espresso.hexValue, _ended);

  Future<void> pourWithConfirmedTare() async {
    await state(De1StateEnum.idle.hexValue, 0);
    await sample(150);
    await preheat();
    await sample(150);
    await sample(0);
    await pour();
    await sample(0);
  }

  ShotStateEvent get shotState => events.last;

  ShotRecord get savedShot => storage.shots.values.single;

  Iterable<ShotDecisionReason> get decisions =>
      events.map((event) => event.decision?.reason).nonNulls;

  Iterable<int> get requestedStates => transport.writes
      .where(
        (write) => write.characteristicUUID == Endpoint.requestedState.uuid,
      )
      .map((write) => write.data.first);
}

Future<List<Map<String, dynamic>>> _openFeed(
  HttpServer server,
  String path,
) async {
  final channel = IOWebSocketChannel.connect(
    Uri.parse('ws://127.0.0.1:${server.port}$path'),
  );
  final frames = <Map<String, dynamic>>[];
  channel.stream.listen(
    (value) => frames.add(jsonDecode(value as String) as Map<String, dynamic>),
  );
  addTearDown(() => channel.sink.close());
  await channel.ready;
  await _until(() => frames.isNotEmpty);
  return frames;
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('the condition did not come');
    await pumpEventQueue();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('both scale feeds show in idle that the scale is silent', () async {
    final bench = await _Bench.start();
    final registry = AuxiliaryScaleRegistry();
    addTearDown(registry.dispose);
    final app = Router().plus;
    ScaleHandler(
      controller: bench.scaleController,
      de1Controller: bench.de1Controller,
      settingsController: bench.settingsController,
      auxiliaryScaleRegistry: registry,
    ).addRoutes(app);
    final server = await shelf_io.serve(
      app.call,
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(() => server.close(force: true));
    final id = Uri.encodeComponent(
      bench.scaleController.connectedScale().deviceId,
    );
    final feeds = [
      await _openFeed(server, '/ws/v1/scale/snapshot'),
      await _openFeed(server, '/ws/v1/scales/$id/snapshot'),
    ];

    await bench.state(De1StateEnum.idle.hexValue, 0);
    await bench.sample(0, stale: true);
    await bench.sample(12);

    for (final frames in feeds) {
      await _until(
        () => frames.where((frame) => frame.containsKey('weight')).length == 2,
      );
      final weights = frames.where((frame) => frame.containsKey('weight'));
      expect(weights.map((frame) => frame['stale']), [true, false]);
    }
  });

  test('a scale that goes silent in the pour is lost until the shot ends and '
      'its samples are not saved as a weight', () async {
    final bench = await _Bench.start();
    await bench.pourWithConfirmedTare();
    await bench.sample(8);
    expect(bench.shotState.scaleLost, isFalse);
    final framesBefore = bench.events.length;

    await bench.sample(0, stale: true);

    expect(bench.events.length, framesBefore + 1);
    expect(bench.shotState.event, 'state');
    expect(bench.shotState.state, ShotState.pouring);
    expect(bench.shotState.scaleConnected, isTrue);
    expect(bench.shotState.scaleLost, isTrue);

    await bench.sample(0, stale: true);
    await bench.sample(20);
    expect(bench.events.length, framesBefore + 1);
    await bench.end();
    await bench.sample(20);
    await _until(() => bench.storage.shots.isNotEmpty);

    final ending = bench.events.skip(framesBefore);
    expect(
      ending
          .where((event) => event.state != ShotState.idle)
          .every((event) => event.scaleLost),
      isTrue,
    );
    final weights = bench.savedShot.measurements
        .map((measurement) => measurement.scale?.weight)
        .toList();
    final lastWeight = weights.lastIndexOf(8);
    expect(lastWeight, greaterThan(0));
    expect(weights.skip(lastWeight + 1), isNotEmpty);
    expect(weights.skip(lastWeight + 1), everyElement(isNull));
    expect(bench.requestedStates, isEmpty);
  });

  test('a saved shot has no stale field', () async {
    final bench = await _Bench.start();
    await bench.pourWithConfirmedTare();
    await bench.sample(8);
    await bench.end();
    for (var sample = 0; sample < 12; sample++) {
      await bench.sample(8);
    }
    await _until(() => bench.storage.shots.isNotEmpty);

    final scales = bench.savedShot.measurements
        .map((measurement) => measurement.scale?.toJson())
        .nonNulls;
    expect(scales, isNotEmpty);
    expect(scales.any((scale) => scale.containsKey('stale')), isFalse);
  });

  test('a silent scale before the tare gives a shot with no weight and no '
      'stop', () async {
    final bench = await _Bench.start();
    await bench.state(De1StateEnum.idle.hexValue, 0);
    await bench.sample(0, stale: true);
    await bench.preheat();
    await bench.sample(0, stale: true);

    expect(bench.shotState.state, ShotState.preheating);
    expect(bench.shotState.scaleLost, isTrue);

    await bench.pour();
    await bench.sample(0, stale: true);
    await bench.end();
    await bench.sample(0, stale: true);
    await _until(() => bench.storage.shots.isNotEmpty);

    expect(
      bench.savedShot.measurements.map((measurement) => measurement.scale),
      everyElement(isNull),
    );
    expect(bench.decisions, [ShotDecisionReason.machineEnded]);
    expect(bench.requestedStates, isEmpty);
  });

  test('a silent scale before the tare stops a shot that needs a '
      'scale', () async {
    final bench = await _Bench.start(blockOnNoScale: true);
    await bench.state(De1StateEnum.idle.hexValue, 0);
    await bench.sample(0, stale: true);
    await bench.preheat();
    await bench.sample(0, stale: true);
    await _until(() => bench.requestedStates.isNotEmpty);

    expect(bench.decisions, [ShotDecisionReason.tareUnconfirmed]);
    expect(bench.requestedStates, [De1StateEnum.idle.hexValue]);
    expect(bench.storage.shots, isEmpty);
  });

  test('a silent scale after the tare does not stop a shot that needs a '
      'scale', () async {
    final bench = await _Bench.start(blockOnNoScale: true);
    await bench.pourWithConfirmedTare();

    await bench.sample(0, stale: true);

    expect(bench.shotState.state, ShotState.pouring);
    expect(bench.shotState.scaleLost, isTrue);
    expect(bench.decisions, isEmpty);
    expect(bench.requestedStates, isEmpty);
  });

  for (final silent in [true, false]) {
    test('a step weight exit ${silent ? 'does not fire' : 'fires'} when the '
        'scale was ${silent ? '' : 'not '}silent in the shot', () async {
      final bench = await _Bench.start();
      bench.workflowController.setWorkflow(
        bench.workflowController.currentWorkflow.copyWith(
          profile: _profileWithStepWeight(10),
        ),
      );
      await bench.pourWithConfirmedTare();
      await bench.sample(0, stale: silent);

      await bench.sample(30);
      await bench.sample(30);

      expect(
        bench.requestedStates,
        silent ? isEmpty : [De1StateEnum.skipToNext.hexValue],
      );
    });
  }
}
