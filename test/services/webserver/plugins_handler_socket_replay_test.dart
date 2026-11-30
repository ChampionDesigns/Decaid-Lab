import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/plugins/plugin_loader_service.dart';
import 'package:reaprime/src/plugins/plugin_manager.dart';
import 'package:reaprime/src/plugins/plugin_manifest.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:shelf_plus/shelf_plus.dart';
import 'package:web_socket_channel/io.dart';

import '../../plugins/plugin_test_helpers.dart';

class _SettingsPluginLoaderService extends Fake implements PluginLoaderService {
  @override
  Future<Map<String, dynamic>> pluginSettings(String pluginId) async => {};

  @override
  Future<void> savePluginSettings(
    String pluginId,
    Map<String, dynamic> settings,
  ) async {}
}

const _weatherPlugin = 'weather.plugin';
const _otherPlugin = 'other.plugin';
const _quiet = Duration(milliseconds: 300);

PluginManifest _manifest(String id) => PluginManifest(
  id: id,
  name: id,
  author: 'Test',
  description: 'Test',
  version: '1.0.0',
  apiVersion: 1,
  permissions: const {PluginPermissions.api, PluginPermissions.emit},
  settings: const {},
  api: PluginApi(
    endpoints: [
      ApiEndpoint(id: 'weather', type: ApiEndpointType.websocket, data: {}),
      ApiEndpoint(id: 'other', type: ApiEndpointType.websocket, data: {}),
      ApiEndpoint(id: 'push', type: ApiEndpointType.http, data: {}),
    ],
  ),
);

String _pluginJs(String id) =>
    '''
  function createPlugin(host) {
    return {
      id: "$id",
      handleHttpRequest: (request) => {
        host.emit(request.body.event, request.body.payload);
        return {status: 200, headers: {}, body: "{}"};
      }
    };
  }
''';

class _Socket {
  _Socket(this.channel) {
    channel.stream.listen((frame) => frames.add(jsonDecode(frame as String)));
  }

  final IOWebSocketChannel channel;
  final List<Object?> frames = [];

  Future<void> waitForFrames(int count) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (frames.length < count && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
}

void main() {
  late PluginManager manager;
  late RouterPlus app;
  late HttpServer server;
  final sockets = <_Socket>[];

  Future<void> loadPlugin(String id) => manager.loadPlugin(
    id: id,
    manifest: _manifest(id),
    settings: {},
    jsCode: _pluginJs(id),
  );

  Future<void> emit(String pluginId, String event, Object? payload) async {
    final response = await app.call(
      Request(
        'POST',
        Uri.parse('http://localhost/api/v1/plugins/$pluginId/push'),
        body: jsonEncode({'event': event, 'payload': payload}),
        headers: {'content-type': 'application/json'},
      ),
    );
    expect(response.statusCode, 200);
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  Future<_Socket> open(String pluginId, String endpoint) async {
    final channel = IOWebSocketChannel.connect(
      Uri(
        scheme: 'ws',
        host: server.address.address,
        port: server.port,
        path: '/ws/v1/plugins/$pluginId/$endpoint',
      ),
    );
    await channel.ready;
    final socket = _Socket(channel);
    sockets.add(socket);
    return socket;
  }

  setUp(() async {
    manager = PluginManager(
      kvStore: FakeKeyValueStoreService(),
      pluginHttpTimeout: const Duration(seconds: 5),
    );
    await loadPlugin(_weatherPlugin);
    await loadPlugin(_otherPlugin);
    app = Router().plus;
    PluginsHandler(
        pluginManager: manager,
        pluginService: _SettingsPluginLoaderService(),
      )
      ..watchPluginEmits()
      ..addRoutes(app);
    server = await io.serve(app.call, InternetAddress.loopbackIPv4, 0);
  });

  tearDown(() async {
    for (final socket in sockets) {
      await socket.channel.sink.close();
    }
    sockets.clear();
    await server.close(force: true);
    manager.cancelAllOperations();
  });

  test(
    'a new socket first receives the last payload of its endpoint',
    () async {
      await emit(_weatherPlugin, 'weather', {'temperature': 20});
      await emit(_weatherPlugin, 'weather', {'temperature': 21.4});

      final socket = await open(_weatherPlugin, 'weather');
      await socket.waitForFrames(1);
      await Future<void>.delayed(_quiet);

      expect(socket.frames, [
        {'temperature': 21.4},
      ]);
    },
  );

  test(
    'a socket never receives the last payload of another endpoint or plugin',
    () async {
      await emit(_weatherPlugin, 'other', 'other endpoint');
      await emit(_otherPlugin, 'weather', 'other plugin');

      final socket = await open(_weatherPlugin, 'weather');
      await Future<void>.delayed(_quiet);
      expect(socket.frames, isEmpty);

      await emit(_weatherPlugin, 'weather', 'live');
      await socket.waitForFrames(1);
      expect(socket.frames, ['live']);
    },
  );

  test('no replay before the plugin emits on the endpoint', () async {
    final socket = await open(_weatherPlugin, 'weather');
    await Future<void>.delayed(_quiet);
    expect(socket.frames, isEmpty);

    await emit(_weatherPlugin, 'weather', 'first');
    await socket.waitForFrames(1);
    await Future<void>.delayed(_quiet);
    expect(socket.frames, ['first']);
  });

  test('the replayed frame is followed by each live emit once', () async {
    await emit(_weatherPlugin, 'weather', 'cached');
    final socket = await open(_weatherPlugin, 'weather');
    await socket.waitForFrames(1);

    await emit(_weatherPlugin, 'weather', 'live');
    await socket.waitForFrames(2);
    await Future<void>.delayed(_quiet);

    expect(socket.frames, ['cached', 'live']);
  });

  test('a reload of the plugin drops the cached payload', () async {
    await emit(_weatherPlugin, 'weather', 'old version');
    await manager.unloadPlugin(_weatherPlugin);
    await loadPlugin(_weatherPlugin);

    final socket = await open(_weatherPlugin, 'weather');
    await Future<void>.delayed(_quiet);
    expect(socket.frames, isEmpty);
  });

  test('a settings change drops the cached payload', () async {
    await emit(_weatherPlugin, 'weather', 'old location');
    await emit(_otherPlugin, 'weather', 'kept');

    final response = await app.call(
      Request(
        'POST',
        Uri.parse('http://localhost/api/v1/plugins/$_weatherPlugin/settings'),
        body: jsonEncode({'location': 'new'}),
      ),
    );
    expect(response.statusCode, 200);

    final weather = await open(_weatherPlugin, 'weather');
    final other = await open(_otherPlugin, 'weather');
    await other.waitForFrames(1);
    await Future<void>.delayed(_quiet);
    expect(weather.frames, isEmpty);
    expect(other.frames, ['kept']);
  });
}
