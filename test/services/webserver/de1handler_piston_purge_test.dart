import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/device/de1_interface.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/mock_de1/mock_de1.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_plus/shelf_plus.dart';
import 'package:web_socket_channel/io.dart';
import 'package:yaml/yaml.dart';

import '../../helpers/fake_ble_transport.dart';
import '../../helpers/mock_device_discovery_service.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

List<int> _requestedStates(FakeBleTransport t) => t.writes
    .where((w) => w.characteristicUUID == Endpoint.requestedState.uuid)
    .map((w) => w.data.first)
    .toList();

void main() {
  late Handler handler;
  late FakeBleTransport transport;

  Future<void> wireWith(De1Interface device) async {
    final deviceController = DeviceController([MockDeviceDiscoveryService()]);
    await deviceController.initialize();
    final controller = De1Controller(controller: deviceController);
    await controller.connectToDe1(device);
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

  Future<Bengle> wireBengle({
    required int featureCaps,
    List<int> statusWords = const [0x101, 0x101, 0x101],
  }) async {
    transport = FakeBleTransport();
    addTearDown(transport.dispose);
    final bengle = Bengle(transport: transport);
    transport.queueOnConnectResponses(v13Model: 128, featureCaps: featureCaps);
    transport.queuePaletteHydrationResponses();
    transport.queueMmrResponseIntSequence(MMRItem.pumpPurgeStatus, statusWords);
    await wireWith(bengle);
    await transport.completeNativeShapeConnectRead();
    addTearDown(bengle.onDisconnect);
    transport.writes.clear();
    return bengle;
  }

  Future<Response> send(String method, String path) async =>
      await handler(Request(method, Uri.parse('http://localhost$path')));

  Future<Map<String, dynamic>> body(Response res) async =>
      jsonDecode(await res.readAsString()) as Map<String, dynamic>;

  group('GET /api/v1/machine/pistonPurge', () {
    test('gives support and the decoded status', () async {
      await wireBengle(featureCaps: 0x3);
      final res = await send('GET', '/api/v1/machine/pistonPurge');
      expect(res.statusCode, 200);
      expect(await body(res), {
        'supported': true,
        'status': {
          'purgeRequired': true,
          'cause': 'transport',
          'causeCode': 1,
          'stage': null,
          'stageCode': 0,
          'lastResult': 'none',
          'lastResultCode': 0,
          'raw': 0x101,
        },
      });
    });

    test('gives supported false and no status when bit 1 is clear', () async {
      await wireBengle(featureCaps: 0x1);
      final res = await send('GET', '/api/v1/machine/pistonPurge');
      expect(res.statusCode, 200);
      expect(await body(res), {'supported': false, 'status': null});
    });

    test('gives supported false on a DE1', () async {
      await wireWith(MockDe1());
      final res = await send('GET', '/api/v1/machine/pistonPurge');
      expect(res.statusCode, 200);
      expect(await body(res), {'supported': false, 'status': null});
    });
  });

  group('POST /api/v1/machine/pistonPurge', () {
    test('sends request 0x17 and reports only that it went out', () async {
      await wireBengle(featureCaps: 0x3);
      final res = await send('POST', '/api/v1/machine/pistonPurge');
      expect(res.statusCode, 202);
      expect(await body(res), {'requestSent': true});
      expect(_requestedStates(transport), [0x17]);
    });

    test('is refused with a clear error and sends nothing when not '
        'supported', () async {
      await wireBengle(featureCaps: 0x1);
      final res = await send('POST', '/api/v1/machine/pistonPurge');
      expect(res.statusCode, 409);
      final json = await body(res);
      expect(json['type'], 'piston_purge_unsupported');
      expect(json['error'], contains('not supported'));
      expect(_requestedStates(transport), isEmpty);
    });

    test('is refused on a DE1', () async {
      final de1 = MockDe1();
      await wireWith(de1);
      final res = await send('POST', '/api/v1/machine/pistonPurge');
      expect(res.statusCode, 409);
      expect((await body(res))['type'], 'piston_purge_unsupported');
    });
  });

  group('PUT /api/v1/machine/state/pistonPurge', () {
    test('sends 0x17 when supported', () async {
      await wireBengle(featureCaps: 0x3);
      final res = await send('PUT', '/api/v1/machine/state/pistonPurge');
      expect(res.statusCode, 200);
      expect(_requestedStates(transport), [0x17]);
    });

    test('is refused and sends nothing when not supported', () async {
      await wireBengle(featureCaps: 0x1);
      final res = await send('PUT', '/api/v1/machine/state/pistonPurge');
      expect(res.statusCode, 409);
      expect((await body(res))['type'], 'piston_purge_unsupported');
      expect(_requestedStates(transport), isEmpty);
    });

    test('is refused on a DE1', () async {
      await wireWith(MockDe1());
      final res = await send('PUT', '/api/v1/machine/state/pistonPurge');
      expect(res.statusCode, 409);
    });

    test('idle stops the purge with request 0x02', () async {
      await wireBengle(featureCaps: 0x3);
      await send('POST', '/api/v1/machine/pistonPurge');
      final res = await send('PUT', '/api/v1/machine/state/idle');
      expect(res.statusCode, 200);
      expect(_requestedStates(transport), [0x17, 0x02]);
    });
  });

  group('GET /api/v1/machine/capabilities', () {
    test('lists pistonPurge only when supported', () async {
      await wireBengle(featureCaps: 0x3);
      var res = await send('GET', '/api/v1/machine/capabilities');
      expect((await body(res))['capabilities'], contains('pistonPurge'));

      await wireBengle(featureCaps: 0x1);
      res = await send('GET', '/api/v1/machine/capabilities');
      expect((await body(res))['capabilities'], isNot(contains('pistonPurge')));
    });
  });

  group('WebSocket /ws/v1/machine/pistonPurge', () {
    late HttpServer server;

    Future<Stream<Map<String, dynamic>>> open() async {
      server = await shelf_io.serve(handler, InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final socket = IOWebSocketChannel.connect(
        Uri.parse('ws://127.0.0.1:${server.port}/ws/v1/machine/pistonPurge'),
      );
      addTearDown(() => socket.sink.close());
      return socket.stream
          .map((m) => jsonDecode(m.toString()) as Map<String, dynamic>)
          .asBroadcastStream();
    }

    test('sends the current status, then each new status', () async {
      await wireBengle(featureCaps: 0x3, statusWords: [0x101, 0x01000100]);
      final frames = await open();
      final first = await frames.first.timeout(const Duration(seconds: 2));
      expect(first['supported'], isTrue);
      expect(first['status']['purgeRequired'], isTrue);

      final next = frames.firstWhere(
        (f) => f['status']?['purgeRequired'] == false,
      );
      transport.emitNotification(Endpoint.stateInfo, [0x03, 21]);
      final cleared = await next.timeout(const Duration(seconds: 2));
      expect(cleared['status']['lastResult'], 'done');
    });

    test('sends supported false on a DE1', () async {
      await wireWith(MockDe1());
      final frames = await open();
      final first = await frames.first.timeout(const Duration(seconds: 2));
      expect(first, {'supported': false, 'status': null});
    });
  });

  group('rest_v1.yml Piston Purge schemas', () {
    late YamlMap schemas;

    setUp(() {
      final spec = loadYaml(
        File('assets/api/rest_v1.yml').readAsStringSync(),
      ) as YamlMap;
      schemas = (spec['components'] as YamlMap)['schemas'] as YamlMap;
    });

    YamlMap property(String schema, String name) =>
        ((schemas[schema] as YamlMap)['properties'] as YamlMap)[name]
            as YamlMap;

    test('status is a nullable PistonPurgeStatus in OpenAPI 3.0 form', () {
      final status = property('PistonPurgeState', 'status');
      expect(status['nullable'], isTrue);
      expect(status['oneOf'], isNull);
      expect((status['allOf'] as YamlList).single, {
        r'$ref': '#/components/schemas/PistonPurgeStatus',
      });
    });

    test('stage is a nullable string in OpenAPI 3.0 form', () {
      final stage = property('PistonPurgeStatus', 'stage');
      expect(stage['type'], 'string');
      expect(stage['nullable'], isTrue);
    });

    test('no schema in the file uses a type list or the null type', () {
      final offending = <String>[];
      void visit(Object? node, String path) {
        if (node is YamlMap) {
          final type = node['type'];
          if (type is YamlList || type == 'null') offending.add(path);
          node.forEach((k, v) => visit(v, '$path/$k'));
        } else if (node is YamlList) {
          for (var i = 0; i < node.length; i++) {
            visit(node[i], '$path/$i');
          }
        }
      }

      visit(loadYaml(File('assets/api/rest_v1.yml').readAsStringSync()), '');
      expect(offending, isEmpty);
    });
  });
}
