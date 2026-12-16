import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:reaprime/src/models/device/de1_rawmessage.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/transport/ble_timeout_exception.dart';
import 'package:reaprime/src/models/errors.dart';

import '../../../../../../helpers/fake_ble_transport.dart';
import '../../../../../../helpers/fake_time.dart';
import '../../../../../../helpers/queue_fault_ble.dart';

String _hex(int byte) => byte.toRadixString(16).padLeft(2, '0');

int _code(MachineState state) => De1StateEnum.fromMachineState(state).hexValue;

final int _idle = _code(MachineState.idle);

final class _TimeoutOnceTransport extends FakeBleTransport {
  int? timeoutStateByte;
  Completer<void>? disconnectHold;
  final Completer<void> recoveryStarted = Completer<void>();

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
    if (characteristicUUID == Endpoint.requestedState.uuid &&
        data.first == timeoutStateByte) {
      timeoutStateByte = null;
      throw BleTimeoutException('state write after dispatch');
    }
  }

  @override
  Future<void> disconnect() async {
    if (!recoveryStarted.isCompleted) recoveryStarted.complete();
    final hold = disconnectHold;
    if (hold != null) await hold.future;
    await super.disconnect();
  }
}

final class _EndpointWriteDe1 extends UnifiedDe1 {
  _EndpointWriteDe1({required super.transport, required super.newStopwatch});

  Future<void> writeState(int stateByte, {required bool withResponse}) =>
      writeEndpoint(
        Endpoint.requestedState,
        Uint8List.fromList([stateByte]),
        withResponse: withResponse,
      );
}

enum _PumpStartPath {
  typed('typed request'),
  raw('raw WebSocket write'),
  endpointWithResponse('requestedState write with response'),
  endpointWithoutResponse('requestedState write without response');

  final String description;
  const _PumpStartPath(this.description);
}

De1RawMessage _rawStateWrite(int stateByte) => De1RawMessage(
  type: De1RawMessageType.request,
  operation: De1RawOperationType.write,
  characteristicUUID: Endpoint.requestedState.uuid,
  payload: _hex(stateByte),
);

Future<Object?> _outcome(Future<void> request) =>
    request.then<Object?>((_) => null, onError: (Object e) => e);

void main() {
  late FakeTime time;
  late _TimeoutOnceTransport transport;
  late _EndpointWriteDe1 de1;
  late List<Object?> rawFailures;

  setUp(() async {
    time = FakeTime();
    transport = _TimeoutOnceTransport();
    addTearDown(transport.dispose);
    await time.drive(() async {
      transport.queueOnConnectResponses();
      de1 = _EndpointWriteDe1(
        transport: transport,
        newStopwatch: time.newStopwatch,
      );
      await de1.onConnect();
    });
    transport.writes.clear();
    rawFailures = [];
    final logSub = Logger.root.onRecord.listen((record) {
      if (record.message.startsWith('Failed to process raw')) {
        rawFailures.add(record.error);
      }
    });
    addTearDown(logSub.cancel);
  });

  List<int> requestedStates() => [
    for (final w in transport.writes)
      if (w.characteristicUUID == Endpoint.requestedState.uuid) w.data.first,
  ];

  Future<Object?> sendPumpStart(_PumpStartPath path, MachineState state) =>
      time.run(() {
        final stateByte = _code(state);
        switch (path) {
          case _PumpStartPath.typed:
            return _outcome(de1.requestState(state));
          case _PumpStartPath.raw:
            de1.sendRawMessage(_rawStateWrite(stateByte));
            return Future<Object?>.value();
          case _PumpStartPath.endpointWithResponse:
            return _outcome(de1.writeState(stateByte, withResponse: true));
          case _PumpStartPath.endpointWithoutResponse:
            return _outcome(de1.writeState(stateByte, withResponse: false));
        }
      });

  Future<Object?> sendIdle({required bool raw}) => time.run(() {
    if (raw) {
      return _outcome(
        Future.sync(() => de1.sendRawMessage(_rawStateWrite(_idle))),
      );
    }
    return _outcome(de1.requestState(MachineState.idle));
  });

  const pumpStarts = [
    MachineState.espresso,
    MachineState.steam,
    MachineState.skipStep,
  ];

  for (final path in _PumpStartPath.values) {
    for (final pumpStart in pumpStarts) {
      for (final rawIdle in [false, true]) {
        test('a ${path.description} of ${pumpStart.name} that times out '
            'on BLE is not sent again after a ${rawIdle ? 'raw' : 'typed'} '
            'idle during the link recovery', () async {
          transport.timeoutStateByte = _code(pumpStart);
          final hold = transport.disconnectHold = Completer<void>();

          final pumpOutcome = sendPumpStart(path, pumpStart);
          await time.until(() => transport.recoveryStarted.isCompleted);
          final idleOutcome = sendIdle(raw: rawIdle);
          await time.until(() => requestedStates().contains(_idle));
          hold.complete();

          expect(await time.drive(() => idleOutcome), isNull);
          final pumpResult = await time.drive(() => pumpOutcome);
          await time.elapse(const Duration(seconds: 2));

          expect(requestedStates(), [_code(pumpStart), _idle]);
          if (path == _PumpStartPath.raw) {
            expect(rawFailures, [isA<De1WriteSupersededException>()]);
          } else {
            expect(pumpResult, isA<De1WriteSupersededException>());
          }
        });
      }
    }

    test('a ${path.description} of espresso that times out on BLE with no '
        'idle is sent again once', () async {
      final espresso = _code(MachineState.espresso);
      transport.timeoutStateByte = espresso;

      final pumpOutcome = sendPumpStart(path, MachineState.espresso);
      expect(await time.drive(() => pumpOutcome), isNull);
      await time.until(() => requestedStates().length == 2);
      await time.elapse(const Duration(seconds: 2));

      expect(requestedStates(), [espresso, espresso]);
      expect(rawFailures, isEmpty);
    });
  }
}
