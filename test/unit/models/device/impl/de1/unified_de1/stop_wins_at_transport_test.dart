import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:reaprime/src/models/device/de1_rawmessage.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/requested_state_write.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1_transport.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/transport/ble_timeout_exception.dart';
import 'package:reaprime/src/models/errors.dart';

import '../../../../../../helpers/fake_ble_transport.dart';
import '../../../../../../helpers/fake_serial_transport.dart';

String _hex(int byte) => byte.toRadixString(16).padLeft(2, '0').toUpperCase();

final _idle = De1StateEnum.idle.hexValue;
final _sleep = De1StateEnum.sleep.hexValue;
final _schedIdle = De1StateEnum.schedIdle.hexValue;
final _pumpStartBytes = pumpStartStateBytes.toList()..sort();

final class _TimeoutOnceTransport extends FakeBleTransport {
  String? timeoutCharacteristic;
  int? timeoutFirstByte;
  Completer<void>? disconnectHold;
  final Completer<void> recoveryStarted = Completer<void>();

  void timeOutOnce(String characteristic, int firstByte) {
    timeoutCharacteristic = characteristic;
    timeoutFirstByte = firstByte;
  }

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
    if (characteristicUUID == timeoutCharacteristic &&
        data.first == timeoutFirstByte) {
      timeoutCharacteristic = null;
      throw BleTimeoutException('write after dispatch');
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

De1RawMessage _rawWrite(Endpoint endpoint, String payload) => De1RawMessage(
  type: De1RawMessageType.request,
  operation: De1RawOperationType.write,
  characteristicUUID: endpoint.uuid,
  payload: payload,
);

void main() {
  test('each guided descale phase is a pump start', () {
    expect(
      pumpStartStateBytes,
      containsAll([
        De1StateEnum.cooldown.hexValue,
        De1StateEnum.descale.hexValue,
        De1StateEnum.waterPathRinse.hexValue,
      ]),
    );
  });

  test('each group cleaning run is a pump start', () {
    expect(pumpStartStateBytes, containsAll([0x12, 0x1A]));
  });

  group('BLE', () {
    late _TimeoutOnceTransport transport;
    late UnifiedDe1 de1;
    late List<De1RawMessage> echoes;
    late List<Object?> rawFailures;
    late StreamController<void> rawEvents;

    setUp(() async {
      transport = _TimeoutOnceTransport();
      addTearDown(transport.dispose);
      transport.queueOnConnectResponses();
      de1 = UnifiedDe1(transport: transport);
      await de1.onConnect();
      transport.writes.clear();
      echoes = [];
      rawFailures = [];
      rawEvents = StreamController<void>.broadcast();
      addTearDown(rawEvents.close);
      final echoSub = de1.rawOutStream.listen((message) {
        if (message.operation != De1RawOperationType.write) return;
        echoes.add(message);
        rawEvents.add(null);
      });
      addTearDown(echoSub.cancel);
      final logSub = Logger.root.onRecord.listen((record) {
        if (record.message.startsWith('Failed to process raw')) {
          rawFailures.add(record.error);
          rawEvents.add(null);
        }
      });
      addTearDown(logSub.cancel);
    });

    List<int> requestedStates() => [
      for (final w in transport.writes)
        if (w.characteristicUUID == Endpoint.requestedState.uuid) w.data.first,
    ];

    Future<void> rawSettled(int count) async {
      while (echoes.length + rawFailures.length < count) {
        await rawEvents.stream.first.timeout(const Duration(seconds: 5));
      }
    }

    void expectNoPumpStartAfterLastStop(List<int> wire) {
      final lastStop = wire.lastIndexWhere(stopStateBytes.contains);
      expect(lastStop, greaterThanOrEqualTo(0), reason: 'wire: $wire');
      expect(
        wire.sublist(lastStop + 1).where(pumpStartStateBytes.contains),
        isEmpty,
        reason: 'wire: $wire',
      );
    }

    for (final pumpByte in _pumpStartBytes) {
      for (final stopByte in [_idle, _sleep]) {
        for (final rawStop in [false, true]) {
          final stopName = stopByte == _idle ? 'idle' : 'sleep';
          final path = rawStop ? 'raw' : 'typed';
          test('a raw 0x${_hex(pumpByte)} write timed out after dispatch is '
              'not sent again after a $path $stopName', () async {
            transport.timeOutOnce(Endpoint.requestedState.uuid, pumpByte);
            final hold = transport.disconnectHold = Completer<void>();

            de1.sendRawMessage(
              _rawWrite(Endpoint.requestedState, _hex(pumpByte)),
            );
            await transport.recoveryStarted.future;
            Future<void>? typedStop;
            if (rawStop) {
              de1.sendRawMessage(
                _rawWrite(Endpoint.requestedState, _hex(stopByte)),
              );
            } else {
              typedStop = de1.requestState(
                stopByte == _idle ? MachineState.idle : MachineState.sleeping,
              );
            }
            hold.complete();
            await typedStop;
            await rawSettled(rawStop ? 2 : 1);

            final wire = requestedStates();
            expect(wire.where((s) => s == pumpByte), hasLength(1));
            expect(wire, contains(stopByte));
            expectNoPumpStartAfterLastStop(wire);
            expect(rawFailures, [isA<De1WriteSupersededException>()]);
            expect(
              echoes.map((e) => e.payload),
              isNot(contains(_hex(pumpByte))),
            );
          });
        }
      }
    }

    for (final stopByte in [_idle, _sleep, _schedIdle]) {
      test(
        'a raw 0x${_hex(stopByte)} write that times out keeps its retry',
        () async {
          transport.timeOutOnce(Endpoint.requestedState.uuid, stopByte);

          de1.sendRawMessage(
            _rawWrite(Endpoint.requestedState, _hex(stopByte)),
          );
          await rawSettled(1);

          expect(requestedStates(), [stopByte, stopByte]);
          expect(rawFailures, isEmpty);
        },
      );
    }

    test(
      'a raw espresso write that times out with no stop is retried once',
      () async {
        final espresso = De1StateEnum.espresso.hexValue;
        transport.timeOutOnce(Endpoint.requestedState.uuid, espresso);

        de1.sendRawMessage(_rawWrite(Endpoint.requestedState, _hex(espresso)));
        await rawSettled(1);

        expect(requestedStates(), [espresso, espresso]);
        expect(rawFailures, isEmpty);
        expect(echoes.single.payload, _hex(espresso));
      },
    );

    test(
      'a raw MMR write that times out keeps its retry across an idle',
      () async {
        transport.timeOutOnce(Endpoint.writeToMMR.uuid, 0x04);
        final hold = transport.disconnectHold = Completer<void>();
        const mmrPayload = '04008038010000000000000000000000000000';

        de1.sendRawMessage(_rawWrite(Endpoint.writeToMMR, mmrPayload));
        await transport.recoveryStarted.future;
        final idle = de1.requestState(MachineState.idle);
        hold.complete();
        await idle;
        await rawSettled(1);

        final mmrWrites = transport.writes
            .where((w) => w.characteristicUUID == Endpoint.writeToMMR.uuid)
            .toList();
        expect(mmrWrites, hasLength(2));
        expect(rawFailures, isEmpty);
      },
    );

    for (final rawStop in [false, true]) {
      test('a raw espresso write that a ${rawStop ? 'raw' : 'typed'} idle '
          'overtakes before dispatch is refused', () async {
        final espresso = De1StateEnum.espresso.hexValue;
        de1.sendRawMessage(_rawWrite(Endpoint.requestedState, _hex(espresso)));
        Future<void>? typedStop;
        if (rawStop) {
          de1.sendRawMessage(_rawWrite(Endpoint.requestedState, _hex(_idle)));
        } else {
          typedStop = de1.requestState(MachineState.idle);
        }
        await typedStop;
        await rawSettled(rawStop ? 2 : 1);

        expect(requestedStates(), [_idle]);
        expect(rawFailures, [isA<De1WriteSupersededException>()]);
      });
    }

    test('a typed espresso request after an idle request is sent', () async {
      final idle = de1.requestState(MachineState.idle);
      final espresso = de1.requestState(MachineState.espresso);
      await idle;
      await espresso;

      expect(requestedStates(), [_idle, De1StateEnum.espresso.hexValue]);
    });

    test('a raw espresso write after a raw idle write is sent', () async {
      final espresso = De1StateEnum.espresso.hexValue;
      de1.sendRawMessage(_rawWrite(Endpoint.requestedState, _hex(_idle)));
      de1.sendRawMessage(_rawWrite(Endpoint.requestedState, _hex(espresso)));
      await rawSettled(2);

      expect(requestedStates(), [_idle, espresso]);
      expect(rawFailures, isEmpty);
    });
  });

  group('serial', () {
    late FakeSerialTransport serial;
    late UnifiedDe1Transport transport;

    setUp(() {
      serial = FakeSerialTransport();
      addTearDown(serial.dispose);
      transport = UnifiedDe1Transport(transport: serial);
    });

    Uint8List bytes(int b) => Uint8List.fromList([b]);

    for (final pumpByte in _pumpStartBytes) {
      for (final stopByte in [_idle, _sleep]) {
        test('a 0x${_hex(pumpByte)} write that a 0x${_hex(stopByte)} write '
            'overtakes before dispatch is refused', () async {
          final pump = transport
              .writeWithResponse(Endpoint.requestedState, bytes(pumpByte))
              .then<Object?>((_) => null, onError: (Object e) => e);
          final stop = transport.writeWithResponse(
            Endpoint.requestedState,
            bytes(stopByte),
          );

          expect(await pump, isA<De1WriteSupersededException>());
          await stop;
          expect(serial.writes, ['<B>${_hex(stopByte).toLowerCase()}']);
        });
      }
    }

    test('a pump-start write after a stop write is sent', () async {
      final stop = transport.writeWithResponse(
        Endpoint.requestedState,
        bytes(_idle),
      );
      final pump = transport.writeWithResponse(
        Endpoint.requestedState,
        bytes(De1StateEnum.espresso.hexValue),
      );
      await stop;
      await pump;

      expect(serial.writes, ['<B>02', '<B>04']);
    });

    test('an MMR write is not refused after a stop', () async {
      final mmr = transport.writeWithResponse(
        Endpoint.writeToMMR,
        Uint8List.fromList([0x04, 0x00, 0x80, 0x38]),
      );
      final stop = transport.writeWithResponse(
        Endpoint.requestedState,
        bytes(_idle),
      );
      await mmr;
      await stop;

      expect(serial.writes, hasLength(2));
      expect(serial.writes.last, '<B>02');
    });

    test('schedIdle is not refused after a stop', () async {
      final sched = transport.writeWithResponse(
        Endpoint.requestedState,
        bytes(_schedIdle),
      );
      final stop = transport.writeWithResponse(
        Endpoint.requestedState,
        bytes(_idle),
      );
      await sched;
      await stop;

      expect(serial.writes, ['<B>15', '<B>02']);
    });
  });
}
