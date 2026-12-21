import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/device/de1_rawmessage.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:shelf_plus/shelf_plus.dart';
import 'package:universal_ble/universal_ble.dart';
import 'package:web_socket_channel/io.dart';

import '../../helpers/fake_time.dart';
import '../../helpers/mock_device_discovery_service.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/queue_fault_ble.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

final int _espresso = _code(MachineState.espresso);
final int _idle = _code(MachineState.idle);

const _notConnected = 'DeviceNotConnectedException: machine not connected';

const _stopDeadline = Duration(seconds: 1);
const _margin = Duration(milliseconds: 900);

int _pendingInQueue(QueueRoutedBleTransport transport) =>
    UniversalBle.getQueueDiagnostics(transport.ble.id).pendingOperations;

void main() {
  late QueueFaultBlePlatform platform;
  late QueueRoutedBleTransport transport;
  late HttpServer server;
  late UnifiedDe1 de1;
  late FakeTime time;

  Future<void> serve() async {
    (platform, transport) = await QueueRoutedBleTransport.start(
      newStopwatch: time.newStopwatch,
    );
    transport.queueOnConnectResponses();
    final deviceController = DeviceController([MockDeviceDiscoveryService()]);
    await deviceController.initialize();
    final controller = De1Controller(controller: deviceController);
    de1 = UnifiedDe1(
      transport: transport,
      stopRecoveryDeadline: _stopDeadline,
      newStopwatch: time.newStopwatch,
    );
    await controller.connectToDe1(de1);
    final settingsController = SettingsController(MockSettingsService());
    await settingsController.loadSettings();
    final app = Router().plus;
    De1Handler(
      controller: controller,
      settingsController: settingsController,
      scaleController: TestScaleController(TestScale()),
      workflowController: WorkflowController(),
    ).addRoutes(app);
    server = await io.serve(app.call, 'localhost', 0);
    transport.routeWrites = true;
  }

  Future<void> start() async {
    time = FakeTime();
    await time.drive(serve);
    addTearDown(() => time.drive(transport.stop));
    addTearDown(() => time.drive(de1.onDisconnect));
    addTearDown(() => time.drive(() => server.close(force: true)));
  }

  Future<HttpClientResponse> put(String path) async {
    final client = HttpClient();
    addTearDown(client.close);
    final request = await client.put('localhost', server.port, path);
    return request.close();
  }

  Future<Map<String, dynamic>> body(HttpClientResponse response) async =>
      jsonDecode(await utf8.decodeStream(response)) as Map<String, dynamic>;

  Future<T> settle<T>(Future<T> future) => time.drive(() => future);

  Future<(Future<HttpClientResponse>,)> heldEspresso() async {
    final espresso = put('/api/v1/machine/state/espresso');
    await time.pumpUntil(() => platform.requestedStates.contains(_espresso));
    return (espresso,);
  }

  Future<(IOWebSocketChannel, List<Map<String, dynamic>>, Future<void>)>
  rawSocket() async {
    final channel = IOWebSocketChannel.connect(
      Uri.parse('ws://localhost:${server.port}/ws/v1/machine/raw'),
    );
    addTearDown(channel.sink.close);
    await settle(channel.ready);
    final frames = <Map<String, dynamic>>[];
    final errorFrame = Completer<void>();
    channel.stream.listen((frame) {
      final decoded = jsonDecode(frame.toString()) as Map<String, dynamic>;
      frames.add(decoded);
      if (decoded.containsKey('error') && !errorFrame.isCompleted) {
        errorFrame.complete();
      }
    }, onError: (_) {});
    return (channel, frames, errorFrame.future);
  }

  void sendRawIdle(IOWebSocketChannel channel, {int state = 0x02}) {
    channel.sink.add(
      jsonEncode(
        De1RawMessage(
          type: De1RawMessageType.request,
          operation: De1RawOperationType.write,
          characteristicUUID: Endpoint.requestedState.uuid,
          payload: state.toRadixString(16).padLeft(2, '0'),
        ).toJson(),
      ),
    );
  }

  Future<void> gattErrorWithIdleBehindFiller(void Function() sendIdle) async {
    final held = platform.holdState(_espresso);
    platform.failState(_espresso, UniversalBleErrorCode.gattError);
    final (espresso,) = await heldEspresso();
    time.run(() => unawaited(de1.setFanThreshhold(50).catchError((_) {})));
    sendIdle();
    await time.pumpUntil(() => _pendingInQueue(transport) == 2);
    held.complete();
    unawaited(espresso.then((r) => r.drain<void>(), onError: (_) {}));
  }

  group('REST: a stop queued behind a GATT write that times out', () {
    for (final stop in [MachineState.idle, MachineState.sleeping]) {
      test('PUT state/${stop.name} answers 200 and reaches the wire after '
          'the queue recovery', () async {
        await start();
        final held = platform.holdState(_espresso);
        final (espresso,) = await heldEspresso();
        final stopped = put('/api/v1/machine/state/${stop.name}');
        await time.pumpUntil(() => _pendingInQueue(transport) == 1);

        expect((await settle(espresso)).statusCode, isNot(200));
        held.complete();

        expect((await settle(stopped)).statusCode, 200);
        expect(platform.requestedStates, [_espresso, _code(stop)]);
      });
    }

    test('PUT state/idle answers an error when the link is gone after the '
        'recovery', () async {
      await start();
      platform.holdState(_espresso);
      final (espresso,) = await heldEspresso();
      final stopped = put('/api/v1/machine/state/idle');
      await time.pumpUntil(() => _pendingInQueue(transport) == 1);
      await settle(espresso);

      final response = await settle(stopped);
      expect(response.statusCode, 500);
      expect((await body(response))['error'], _notConnected);
      expect(platform.requestedStates, [_espresso]);
    });
  });

  for (final stop in [MachineState.idle, MachineState.sleeping]) {
    test('REST: PUT state/${stop.name} cancelled on the GATT error path '
        'answers an error by the deadline when the link recovery stalls, is '
        'not sent later, and the reconnect sends one idle for the lost '
        'stop', () async {
      await start();
      final stall = transport.disconnectHold = Completer<void>();
      addTearDown(() {
        if (!stall.isCompleted) stall.complete();
      });
      late Future<HttpClientResponse> stopped;
      await gattErrorWithIdleBehindFiller(
        () => stopped = put('/api/v1/machine/state/${stop.name}'),
      );

      final (response, elapsed) = await time.settled(
        stopped,
        within: _stopDeadline + _margin,
      );

      expect(elapsed, lessThan(_stopDeadline + _margin));
      response as HttpClientResponse;
      expect(response.statusCode, 500);
      expect((await body(response))['error'], contains('operationCancelled'));
      expect(platform.requestedStates, [_espresso]);
      stall.complete();
      await time.elapse(const Duration(milliseconds: 300));
      expect(platform.requestedStates, [_espresso, _idle]);
    });

    test('raw WebSocket: a ${stop.name} cancelled on the GATT error path gets '
        'an error frame by the deadline when the link recovery stalls, is not '
        'sent later, and the reconnect sends one idle for the lost '
        'stop', () async {
      await start();
      final stall = transport.disconnectHold = Completer<void>();
      addTearDown(() {
        if (!stall.isCompleted) stall.complete();
      });
      final (channel, frames, errorFrame) = await rawSocket();
      await gattErrorWithIdleBehindFiller(
        () => sendRawIdle(channel, state: _code(stop)),
      );

      final (_, elapsed) = await time.settled(
        errorFrame,
        within: _stopDeadline + _margin,
      );

      expect(elapsed, lessThan(_stopDeadline + _margin));
      expect(
        frames.where((f) => f.containsKey('error')).single['error'],
        contains('operationCancelled'),
      );
      expect(platform.requestedStates, [_espresso]);
      stall.complete();
      await time.elapse(const Duration(milliseconds: 300));
      expect(platform.requestedStates, [_espresso, _idle]);
    });
  }

  group('a stop whose own write times out while the link recovery is '
      'slow', () {
    late Completer<void> stall;

    setUp(() async {
      await start();
      stall = transport.disconnectHold = Completer<void>();
      addTearDown(() {
        if (!stall.isCompleted) stall.complete();
      });
      platform.failState(_idle, UniversalBleErrorCode.gattError);
    });

    Future<void> expectSentAgainAfterRecovery() async {
      expect(platform.requestedStates, [_idle]);
      stall.complete();
      await time.until(() => platform.requestedStates.length == 2);
      expect(platform.requestedStates, [_idle, _idle]);
    }

    test('REST: PUT state/idle answers 504 by the deadline', () async {
      final since = time.stopwatch();
      final request = put('/api/v1/machine/state/idle');
      await time.pumpUntil(() => platform.requestedStates.contains(_idle));

      final (response, _) = await time.settled(
        request,
        within: _stopDeadline + _margin,
      );

      expect(since.elapsed, lessThan(_stopDeadline + _margin));
      response as HttpClientResponse;
      expect(response.statusCode, 504);
      expect((await body(response))['error'], contains('BleTimeoutException'));
      await expectSentAgainAfterRecovery();
    });

    test('raw WebSocket: the client gets an error frame by the '
        'deadline', () async {
      final (channel, frames, errorFrame) = await rawSocket();
      final since = time.stopwatch();
      sendRawIdle(channel);
      await time.pumpUntil(() => platform.requestedStates.contains(_idle));

      await time.settled(errorFrame, within: _stopDeadline + _margin);

      expect(since.elapsed, lessThan(_stopDeadline + _margin));
      expect(
        frames.where((f) => f.containsKey('error')).single['error'],
        contains('BleTimeoutException'),
      );
      await expectSentAgainAfterRecovery();
    });
  });

  group('raw WebSocket: a stop queued behind a GATT write that times '
      'out', () {
    test('the idle receipt arrives after the queue recovery', () async {
      await start();
      final (channel, frames, _) = await rawSocket();
      final held = platform.holdState(_espresso);
      final (espresso,) = await heldEspresso();
      sendRawIdle(channel);
      await time.pumpUntil(() => _pendingInQueue(transport) == 1);
      await settle(espresso);
      held.complete();

      await time.until(
        () => frames.any(
          (f) =>
              f['characteristicUUID'] == Endpoint.requestedState.uuid &&
              f['payload'] == '02',
        ),
      );
      expect(frames.where((f) => f.containsKey('error')), isEmpty);
      expect(platform.requestedStates, [_espresso, _code(MachineState.idle)]);
    });

    test('the client gets an error frame when the link is gone after the '
        'recovery', () async {
      await start();
      final (channel, frames, errorFrame) = await rawSocket();
      platform.holdState(_espresso);
      final (espresso,) = await heldEspresso();
      sendRawIdle(channel);
      await time.pumpUntil(() => _pendingInQueue(transport) == 1);
      await settle(espresso);

      await settle(errorFrame);
      expect(frames.where((f) => f.containsKey('error')).single, {
        'error': _notConnected,
      });
      expect(platform.requestedStates, [_espresso]);
    });
  });
}
