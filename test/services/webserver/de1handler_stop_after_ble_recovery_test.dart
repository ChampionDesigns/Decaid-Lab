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
import 'package:web_socket_channel/io.dart';

import '../../helpers/mock_device_discovery_service.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/queue_fault_ble.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

final int _espresso = _code(MachineState.espresso);

const _notConnected = 'DeviceNotConnectedException: machine not connected';

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not reached in 3 s');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late QueueFaultBlePlatform platform;
  late QueueRoutedBleTransport transport;
  late HttpServer server;

  setUp(() async {
    (platform, transport) = await QueueRoutedBleTransport.start();
    addTearDown(transport.stop);
    transport.queueOnConnectResponses();
    final deviceController = DeviceController([MockDeviceDiscoveryService()]);
    await deviceController.initialize();
    final controller = De1Controller(controller: deviceController);
    final de1 = UnifiedDe1(transport: transport);
    await controller.connectToDe1(de1);
    addTearDown(de1.onDisconnect);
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
    addTearDown(() => server.close(force: true));
    transport.routeWrites = true;
  });

  Future<HttpClientResponse> put(String path) async {
    final client = HttpClient();
    addTearDown(client.close);
    final request = await client.put('localhost', server.port, path);
    return request.close();
  }

  Future<Map<String, dynamic>> body(HttpClientResponse response) async =>
      jsonDecode(await utf8.decodeStream(response)) as Map<String, dynamic>;

  Future<(Future<HttpClientResponse>,)> heldEspresso() async {
    final espresso = put('/api/v1/machine/state/espresso');
    await _until(() => platform.requestedStates.contains(_espresso));
    return (espresso,);
  }

  Future<(IOWebSocketChannel, List<Map<String, dynamic>>)> rawSocket() async {
    final channel = IOWebSocketChannel.connect(
      Uri.parse('ws://localhost:${server.port}/ws/v1/machine/raw'),
    );
    addTearDown(channel.sink.close);
    await channel.ready;
    final frames = <Map<String, dynamic>>[];
    channel.stream.listen(
      (frame) => frames.add(jsonDecode(frame.toString())),
      onError: (_) {},
    );
    return (channel, frames);
  }

  void sendRawIdle(IOWebSocketChannel channel) {
    channel.sink.add(
      jsonEncode(
        De1RawMessage(
          type: De1RawMessageType.request,
          operation: De1RawOperationType.write,
          characteristicUUID: Endpoint.requestedState.uuid,
          payload: '02',
        ).toJson(),
      ),
    );
  }

  group('REST: a stop queued behind a GATT write that times out', () {
    for (final stop in [MachineState.idle, MachineState.sleeping]) {
      test('PUT state/${stop.name} answers 200 and reaches the wire after '
          'the queue recovery', () async {
        final held = platform.holdState(_espresso);
        final (espresso,) = await heldEspresso();
        final stopped = put('/api/v1/machine/state/${stop.name}');

        expect((await espresso).statusCode, isNot(200));
        held.complete();

        expect((await stopped).statusCode, 200);
        expect(platform.requestedStates, [_espresso, _code(stop)]);
      });
    }

    test('PUT state/idle answers an error when the link is gone after the '
        'recovery', () async {
      platform.holdState(_espresso);
      final (espresso,) = await heldEspresso();
      final stopped = put('/api/v1/machine/state/idle');
      await espresso;

      final response = await stopped;
      expect(response.statusCode, 500);
      expect((await body(response))['error'], _notConnected);
      expect(platform.requestedStates, [_espresso]);
    });
  });

  group('raw WebSocket: a stop queued behind a GATT write that times '
      'out', () {
    test('the idle receipt arrives after the queue recovery', () async {
      final (channel, frames) = await rawSocket();
      final held = platform.holdState(_espresso);
      final (espresso,) = await heldEspresso();
      sendRawIdle(channel);
      await espresso;
      held.complete();

      await _until(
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
      final (channel, frames) = await rawSocket();
      platform.holdState(_espresso);
      final (espresso,) = await heldEspresso();
      sendRawIdle(channel);
      await espresso;

      await _until(() => frames.any((f) => f.containsKey('error')));
      expect(frames.where((f) => f.containsKey('error')).single, {
        'error': _notConnected,
      });
      expect(platform.requestedStates, [_espresso]);
    });
  });
}
