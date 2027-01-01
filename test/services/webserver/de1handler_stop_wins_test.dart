import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle_mmr.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/de1_rawmessage.dart';
import 'package:reaprime/src/models/device/guided_descale.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:reaprime/src/services/webserver_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:shelf_plus/shelf_plus.dart';
import 'package:yaml/yaml.dart';

import '../../helpers/fake_ble_transport.dart';
import '../../helpers/mock_device_discovery_service.dart';
import '../../helpers/mock_settings_service.dart';
import '../../helpers/test_scale.dart';
import '../../helpers/test_scale_controller.dart';

const _idle = 0x02;
const _sleep = 0x00;
const _schedIdle = 0x15;

final class _HeldMmrWriteTransport extends FakeBleTransport {
  Completer<void>? mmrWriteHold;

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
    if (characteristicUUID != Endpoint.writeToMMR.uuid) return;
    await mmrWriteHold?.future;
  }
}

List<int> _requestedStates(FakeBleTransport t) => t.writes
    .where((w) => w.characteristicUUID == Endpoint.requestedState.uuid)
    .map((w) => w.data.first)
    .toList();

De1RawMessage _rawStateWrite(String payload) => De1RawMessage(
  type: De1RawMessageType.request,
  operation: De1RawOperationType.write,
  characteristicUUID: Endpoint.requestedState.uuid,
  payload: payload,
);

De1RawMessage _rawIdle() => _rawStateWrite('02');

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late Handler handler;
  late _HeldMmrWriteTransport transport;
  late De1Controller controller;
  late Completer<void> slowWrite;

  setUp(() async {
    transport = _HeldMmrWriteTransport();
    addTearDown(transport.dispose);
    final bengle = Bengle(transport: transport);
    transport.queueOnConnectResponses(v13Model: 128, featureCaps: 0xF);
    transport.queueMmrResponseRaw(
      BengleMmr.descaleStatus,
      List.filled(kGuidedDescaleStatusLength, 0),
    );
    transport.queuePaletteHydrationResponses();
    transport.queueMmrResponseIntSequence(BengleMmr.pumpPurgeStatus, const [
      0x101,
      0x101,
      0x101,
    ]);
    final deviceController = DeviceController([MockDeviceDiscoveryService()]);
    await deviceController.initialize();
    controller = De1Controller(controller: deviceController);
    await controller.connectToDe1(bengle);
    final settingsController = SettingsController(MockSettingsService());
    await settingsController.loadSettings();
    final app = Router().plus;
    De1Handler(
      controller: controller,
      settingsController: settingsController,
      scaleController: TestScaleController(TestScale()),
      workflowController: WorkflowController(),
    ).addRoutes(app);
    handler = app.call;
    await transport.completeStepShaperConnectRead();
    addTearDown(bengle.onDisconnect);
    transport.emitNotification(Endpoint.stateInfo, [0x02, 0]);
    await _settle();
    transport.writes.clear();

    slowWrite = Completer<void>();
    addTearDown(() {
      if (!slowWrite.isCompleted) slowWrite.complete();
    });
    unawaited(controller.runDeviceWrite((_) => slowWrite.future));
    await _settle();
  });

  Future<Response> send(String method, String path) =>
      Future.sync(() => handler(Request(method, Uri.parse('http://x$path'))));

  Future<Response> startDescale(GuidedDescalePhase phase) => Future.sync(
    () => handler(
      Request(
        'POST',
        Uri.parse('http://x/api/v1/machine/descale/start'),
        body: jsonEncode({'phase': phase.name}),
      ),
    ),
  );

  Future<Map<String, dynamic>> body(Response res) async =>
      jsonDecode(await res.readAsString()) as Map<String, dynamic>;

  group('an idle request wins over queued state requests', () {
    test('POST pistonPurge queued behind a slow write never reaches the '
        'wire after idle', () async {
      final purge = send('POST', '/api/v1/machine/pistonPurge');
      await _settle();

      final idle = await send('PUT', '/api/v1/machine/state/idle');
      expect(idle.statusCode, 200);
      expect(_requestedStates(transport), [_idle]);

      slowWrite.complete();
      final purgeRes = await purge;
      await _settle();

      expect(_requestedStates(transport), [_idle]);
      expect(purgeRes.statusCode, 409);
      final json = await body(purgeRes);
      expect(json['error'], contains('PistonPurgeStartCancelledException'));
      expect(json['error'], contains('superseded'));
    });

    test('PUT state/pistonPurge queued behind a slow write is dropped by '
        'idle', () async {
      final purge = send('PUT', '/api/v1/machine/state/pistonPurge');
      await _settle();

      expect((await send('PUT', '/api/v1/machine/state/idle')).statusCode, 200);
      slowWrite.complete();

      expect((await purge).statusCode, 409);
      await _settle();
      expect(_requestedStates(transport), [_idle]);
    });

    test('PUT state/espresso queued behind a slow write is dropped by '
        'idle', () async {
      final espresso = send('PUT', '/api/v1/machine/state/espresso');
      await _settle();

      expect((await send('PUT', '/api/v1/machine/state/idle')).statusCode, 200);
      expect(_requestedStates(transport), [_idle]);
      slowWrite.complete();

      expect((await espresso).statusCode, 409);
      await _settle();
      expect(_requestedStates(transport), [_idle]);
    });

    test('in-app espresso, steam, hot water and flush requests fail with a '
        'superseded error and stay off the wire', () async {
      final requests = [
        MachineState.espresso,
        MachineState.steam,
        MachineState.hotWater,
        MachineState.flush,
      ].map(controller.requestMachineState).toList();
      final outcomes = requests
          .map((r) => r.then<Object?>((_) => null, onError: (Object e) => e))
          .toList();
      await _settle();

      await controller.requestMachineState(MachineState.idle);
      slowWrite.complete();

      for (final outcome in outcomes) {
        expect(await outcome, isA<De1WriteSupersededException>());
      }
      await _settle();
      expect(_requestedStates(transport), [_idle]);
    });

    test('a conditional state request queued before idle is dropped', () async {
      var checked = false;
      final skip = controller.requestMachineStateIf(MachineState.skipStep, () {
        checked = true;
        return true;
      });
      final outcome = skip.then<Object?>((_) => null, onError: (e) => e);
      await _settle();

      await controller.requestMachineState(MachineState.idle);
      slowWrite.complete();

      expect(await outcome, isA<De1WriteSupersededException>());
      expect(checked, isFalse);
      await _settle();
      expect(_requestedStates(transport), [_idle]);
    });

    test('a shot step skip queued before idle is dropped', () async {
      final outcome = controller
          .requestShotStepSkip(() => true)
          .then<Object?>((_) => null, onError: (Object e) => e);
      await _settle();

      await controller.requestMachineState(MachineState.idle);
      slowWrite.complete();

      expect(await outcome, isA<De1WriteSupersededException>());
      await _settle();
      expect(_requestedStates(transport), [_idle]);
    });

    test('a raw idle write drops queued REST espresso and pistonPurge '
        'requests', () async {
      final espresso = send('PUT', '/api/v1/machine/state/espresso');
      final purge = send('POST', '/api/v1/machine/pistonPurge');
      await _settle();

      await controller.sendRawMessage(_rawIdle());
      await _settle();
      expect(_requestedStates(transport), [_idle]);
      slowWrite.complete();

      expect((await espresso).statusCode, 409);
      final purgeRes = await purge;
      expect(purgeRes.statusCode, 409);
      expect(
        (await body(purgeRes))['error'],
        contains('PistonPurgeStartCancelledException'),
      );
      await _settle();
      expect(_requestedStates(transport), [_idle]);
    });

    test('a raw state write that is not a stop drops nothing', () async {
      final espresso = send('PUT', '/api/v1/machine/state/espresso');
      await _settle();

      await controller.sendRawMessage(_rawStateWrite('15'));
      slowWrite.complete();

      expect((await espresso).statusCode, 200);
      await _settle();
      expect(_requestedStates(transport), [_schedIdle, 0x04]);
    });

    test('a scheduled wake queued before idle still goes out', () async {
      final wake = controller.requestMachineStateIf(
        MachineState.schedIdle,
        () => true,
      );
      await _settle();

      await controller.requestMachineState(MachineState.idle);
      slowWrite.complete();

      expect(await wake, isTrue);
      await _settle();
      expect(_requestedStates(transport), [
        _idle,
        De1StateEnum.fromMachineState(MachineState.schedIdle).hexValue,
      ]);
    });

    test('a state request made after idle still goes out', () async {
      await controller.requestMachineState(MachineState.idle);
      final purge = controller.requestMachineState(MachineState.pistonPurge);
      slowWrite.complete();

      await purge;
      await _settle();
      expect(_requestedStates(transport), [_idle, 0x17]);
    });

    test('idle drops no queued write that is not a state request', () async {
      var ran = false;
      final other = controller.runDeviceWrite((_) async => ran = true);
      await _settle();

      await controller.requestMachineState(MachineState.idle);
      slowWrite.complete();

      expect(await other, isTrue);
      expect(ran, isTrue);
    });
  });

  group('a sleep request wins over queued state requests', () {
    test('a raw sleep write drops a queued REST espresso', () async {
      final espresso = send('PUT', '/api/v1/machine/state/espresso');
      await _settle();

      await controller.sendRawMessage(_rawStateWrite('00'));
      await _settle();
      expect(_requestedStates(transport), [_sleep]);
      slowWrite.complete();

      final res = await espresso;
      expect(res.statusCode, 409);
      expect((await body(res))['error'], 'Machine write was superseded');
      await _settle();
      expect(_requestedStates(transport), [_sleep]);
    });

    test('PUT state/sleeping goes out at once and drops a queued REST '
        'pistonPurge', () async {
      final purge = send('POST', '/api/v1/machine/pistonPurge');
      await _settle();

      final sleep = await send('PUT', '/api/v1/machine/state/sleeping');
      expect(sleep.statusCode, 200);
      expect(_requestedStates(transport), [_sleep]);
      slowWrite.complete();

      expect((await purge).statusCode, 409);
      await _settle();
      expect(_requestedStates(transport), [_sleep]);
    });

    test('in-app espresso, steam, hot water and flush requests fail with a '
        'superseded error after a sleep request', () async {
      final outcomes =
          [
                MachineState.espresso,
                MachineState.steam,
                MachineState.hotWater,
                MachineState.flush,
              ]
              .map(controller.requestMachineState)
              .map(
                (r) => r.then<Object?>((_) => null, onError: (Object e) => e),
              )
              .toList();
      await _settle();

      await controller.requestMachineState(MachineState.sleeping);
      slowWrite.complete();

      for (final outcome in outcomes) {
        expect(await outcome, isA<De1WriteSupersededException>());
      }
      await _settle();
      expect(_requestedStates(transport), [_sleep]);
    });

    test('a scheduled wake queued before a sleep request still goes '
        'out', () async {
      final wake = controller.requestMachineStateIf(
        MachineState.schedIdle,
        () => true,
      );
      await _settle();

      await controller.requestMachineState(MachineState.sleeping);
      slowWrite.complete();

      expect(await wake, isTrue);
      await _settle();
      expect(_requestedStates(transport), [_sleep, _schedIdle]);
    });
  });

  group('a stop wins over a guided descale start that waits', () {
    Future<void> put(String state) async {
      final res = await send('PUT', '/api/v1/machine/state/$state');
      expect(res.statusCode, 200);
    }

    final stops = <String, (int, Future<void> Function())>{
      'PUT state/idle': (_idle, () => put('idle')),
      'PUT state/sleeping': (_sleep, () => put('sleeping')),
      'a raw idle': (_idle, () => controller.sendRawMessage(_rawIdle())),
      'a raw sleep': (
        _sleep,
        () => controller.sendRawMessage(_rawStateWrite('00')),
      ),
    };

    Future<void> expectCancelled(Response res) async {
      expect(res.statusCode, 409);
      expect(
        (await body(res))['error'],
        contains('GuidedDescaleStartCancelledException'),
      );
    }

    for (final phase in GuidedDescalePhase.values) {
      for (final MapEntry(key: name, value: (stopByte, stop))
          in stops.entries) {
        test('${phase.name} queued behind a slow write is dropped by '
            '$name', () async {
          final start = startDescale(phase);
          await _settle();

          await stop();
          await expectCancelled(await start);
          expect(_requestedStates(transport), [stopByte]);

          slowWrite.complete();
          await _settle();
          expect(_requestedStates(transport), [stopByte]);
        });

        test('${phase.name} is not sent when $name comes during its app flag '
            'write', () async {
          final flagWrite = transport.mmrWriteHold = Completer<void>();
          addTearDown(() {
            if (!flagWrite.isCompleted) flagWrite.complete();
          });
          final start = startDescale(phase);
          slowWrite.complete();
          await _settle();
          expect(
            transport.writes.map((w) => w.characteristicUUID),
            contains(Endpoint.writeToMMR.uuid),
          );

          final stopped = stop();
          await _settle();
          flagWrite.complete();
          await stopped;

          await expectCancelled(await start);
          await _settle();
          expect(_requestedStates(transport), [stopByte]);
        });
      }
    }

    test('a start made after a stop still goes out', () async {
      final dropped = startDescale(GuidedDescalePhase.cooldown);
      await _settle();
      await put('idle');
      await expectCancelled(await dropped);

      final start = startDescale(GuidedDescalePhase.cooldown);
      slowWrite.complete();

      expect((await start).statusCode, 202);
      expect(_requestedStates(transport), [
        _idle,
        De1StateEnum.cooldown.hexValue,
      ]);
    });
  });

  for (final run in ['clean', 'rinse']) {
    test('an idle drops a $run start that waits', () async {
      final start = Future.sync(
        () => handler(
          Request(
            'POST',
            Uri.parse('http://x/api/v1/machine/cleaning/start'),
            body: jsonEncode({'run': run}),
          ),
        ),
      );
      await _settle();

      final idle = await send('PUT', '/api/v1/machine/state/idle');
      expect(idle.statusCode, 200);
      slowWrite.complete();

      expect((await start).statusCode, 409);
      await _settle();
      expect(_requestedStates(transport), [_idle]);
    });
  }

  group('a raw state payload that does not decode', () {
    for (final payload in ['02f', '0', '+2', '0x02', ' 2']) {
      test('"$payload" drops nothing and sends nothing', () async {
        final espresso = send('PUT', '/api/v1/machine/state/espresso');
        await _settle();

        await controller.sendRawMessage(_rawStateWrite(payload));
        await _settle();
        expect(_requestedStates(transport), isEmpty);
        slowWrite.complete();

        expect((await espresso).statusCode, 200);
        await _settle();
        expect(_requestedStates(transport), [0x04]);
      });
    }
  });

  test('rest_v1.yml lists the superseded 409 for both state paths', () {
    final spec =
        loadYaml(File('assets/api/rest_v1.yml').readAsStringSync()) as YamlMap;
    final paths = spec['paths'] as YamlMap;
    const ref = '#/components/schemas/MachineStateRequestSupersededError';
    for (final (path, method) in [
      ('/api/v1/machine/state/{newState}', 'put'),
      ('/api/v1/machine/pistonPurge', 'post'),
    ]) {
      final conflict =
          (((paths[path] as YamlMap)[method] as YamlMap)['responses']
                  as YamlMap)['409']
              as YamlMap;
      final schema =
          ((conflict['content'] as YamlMap)['application/json']
                  as YamlMap)['schema']
              as YamlMap;
      expect(
        (schema['oneOf'] as YamlList).map((s) => s[r'$ref']),
        contains(ref),
      );
    }
    final schemas = (spec['components'] as YamlMap)['schemas'] as YamlMap;
    expect(schemas.containsKey('MachineStateRequestSupersededError'), isTrue);
  });
}
