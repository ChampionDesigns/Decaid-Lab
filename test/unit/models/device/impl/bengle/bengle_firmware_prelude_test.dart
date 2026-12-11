import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:reaprime/src/services/firmware/firmware_managed_apply.dart';

import '../../../../../helpers/fake_ble_transport.dart';
import '../../../../../helpers/profile_upload_transport.dart';

final class _FirmwareSerialTransport extends ProfileUploadSerialTransport {
  static final mapWrite = '<${Endpoint.fwMapRequest.representation}>';
  static final imageWrite = '<${Endpoint.writeToMMR.representation}>';

  @override
  Future<void> writeCommand(String command) async {
    await super.writeCommand(command);
    if (!command.startsWith(mapWrite)) return;
    final isErase =
        command.substring(mapWrite.length + 4, mapWrite.length + 6) == '01';
    final result = isErase ? '00000001000000' : '00000001fffffd';
    injectSerial('[${Endpoint.fwMapRequest.representation}]$result\n');
  }
}

final _stateWrite = '<${Endpoint.requestedState.representation}>';

String _stateCommand(MachineState state) =>
    '$_stateWrite${De1StateEnum.fromMachineState(state).hexValue.toRadixString(16).padLeft(2, '0')}';

List<String> _stateWrites(_FirmwareSerialTransport transport) =>
    transport.writes.where((write) => write.startsWith(_stateWrite)).toList();

List<String> _mapWrites(_FirmwareSerialTransport transport) => transport.writes
    .where((write) => write.startsWith(_FirmwareSerialTransport.mapWrite))
    .toList();

Future<(Bengle, _FirmwareSerialTransport)> _connectedBengle() async {
  final transport = _FirmwareSerialTransport();
  transport.mmrValues[MMRItem.v13Model.address] = 128;
  transport.mmrValues[MMRItem.serialN.address] = 42;
  transport.mmrValues[MMRItem.cpuFirmwareBuild.address] = 1300;
  final machine = Bengle(transport: transport);
  addTearDown(machine.dispose);
  await machine.onConnect();
  transport.writes.clear();
  return (machine, transport);
}

void main() {
  test(
    'a Bengle firmware upload checks its guard and stages over serial',
    () async {
      final transport = _FirmwareSerialTransport();
      transport.mmrValues[MMRItem.v13Model.address] = 128;
      transport.mmrValues[MMRItem.serialN.address] = 42;
      transport.mmrValues[MMRItem.cpuFirmwareBuild.address] = 1300;
      final machine = Bengle(transport: transport);
      addTearDown(machine.dispose);
      await machine.onConnect();
      transport.writes.clear();
      final image = Uint8List.fromList(List.generate(32, (index) => index));
      final progress = <double>[];
      var approvals = 0;

      await machine.updateFirmwareManaged(
        image,
        onProgress: progress.add,
        dispatchCheck: (_) {},
        guard: (boundary) {
          expect(boundary.durableMachineId, '42');
          expect(
            transport.writes.where(
              (write) => write.startsWith(_FirmwareSerialTransport.mapWrite),
            ),
            isEmpty,
          );
          approvals++;
        },
      );

      expect(approvals, 1);
      expect(
        transport.writes.where(
          (write) => write.startsWith(_FirmwareSerialTransport.mapWrite),
        ),
        hasLength(2),
      );
      expect(
        transport.writes.where(
          (write) => write.startsWith(_FirmwareSerialTransport.imageWrite),
        ),
        hasLength(2),
      );
      expect(progress.last, 1);
    },
  );

  group('managed Bengle firmware state requests', () {
    test('the dispatch check runs before the sleep and the update-mode '
        'request', () async {
      final (machine, transport) = await _connectedBengle();
      final stateWritesAtCheck = <int>[];

      await machine.updateFirmwareManaged(
        Uint8List(32),
        onProgress: (_) {},
        dispatchCheck: (_) =>
            stateWritesAtCheck.add(_stateWrites(transport).length),
        guard: (_) {},
      );

      expect(stateWritesAtCheck, [0, 1]);
      expect(_stateWrites(transport).take(2), [
        _stateCommand(MachineState.sleeping),
        _stateCommand(MachineState.fwUpgrade),
      ]);
    });

    test('a refusal before the update-mode request sends no update-mode '
        'request and no erase', () async {
      final (machine, transport) = await _connectedBengle();
      var checks = 0;
      var guardCalls = 0;

      await expectLater(
        machine.updateFirmwareManaged(
          Uint8List(32),
          onProgress: (_) {},
          dispatchCheck: (_) {
            if (++checks < 2) return;
            throw const FirmwareManagedPreEraseRejected(
              FirmwareManagedPreEraseRejection.cancelled,
              'the install was cancelled',
            );
          },
          guard: (_) => guardCalls++,
        ),
        throwsA(isA<FirmwareManagedPreEraseRejected>()),
      );

      expect(checks, 2);
      expect(_stateWrites(transport), [_stateCommand(MachineState.sleeping)]);
      expect(_mapWrites(transport), isEmpty);
      expect(guardCalls, 0);
    });

    test('a cancel during the update-mode delay sends no update-mode '
        'request', () async {
      final (machine, transport) = await _connectedBengle();
      var guardCalls = 0;

      final update = machine.updateFirmwareManaged(
        Uint8List(32),
        onProgress: (_) {},
        dispatchCheck: (_) {},
        guard: (_) => guardCalls++,
      );
      final failure = expectLater(
        update,
        throwsA(isA<FirmwareUpdateCancelledException>()),
      );
      while (_stateWrites(transport).isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await machine.cancelFirmwareUpload();
      await failure;

      expect(
        _stateWrites(transport),
        isNot(contains(_stateCommand(MachineState.fwUpgrade))),
      );
      expect(_mapWrites(transport), isEmpty);
      expect(guardCalls, 0);
    });

    test('a reconnect during the update-mode delay sends no update-mode '
        'request', () async {
      final (machine, transport) = await _connectedBengle();
      var guardCalls = 0;

      final update = machine.updateFirmwareManaged(
        Uint8List(32),
        onProgress: (_) {},
        dispatchCheck: (_) {},
        guard: (_) => guardCalls++,
      );
      final failure = expectLater(
        update,
        throwsA(
          isA<FirmwareManagedPreEraseRejected>().having(
            (error) => error.reason,
            'reason',
            FirmwareManagedPreEraseRejection.sessionMismatch,
          ),
        ),
      );
      while (_stateWrites(transport).isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await machine.onDisconnect();
      await machine.onConnect();
      await failure;

      expect(
        _stateWrites(transport),
        isNot(contains(_stateCommand(MachineState.fwUpgrade))),
      );
      expect(_mapWrites(transport), isEmpty);
      expect(guardCalls, 0);
    });
  });

  group('Bengle.beforeFirmwareUpload', () {
    test('requests MachineState.fwUpgrade', () async {
      final transport = FakeBleTransport();
      addTearDown(transport.dispose);
      final bengle = Bengle(transport: transport);

      // ignore: invalid_use_of_protected_member
      await bengle.beforeFirmwareUpload();

      expect(transport.lastRequestedState, MachineState.fwUpgrade);
      final stateWrites = transport.writes
          .where((w) => w.characteristicUUID == Endpoint.requestedState.uuid)
          .toList();
      expect(stateWrites, hasLength(1));
      expect(stateWrites.single.data[0], 0x16);
    });

    test(
      'updateFirmware drives sleeping -> fwUpgrade write sequence on the wire',
      () async {
        final transport = FakeBleTransport();
        addTearDown(transport.dispose);
        transport.queueOnConnectResponses(v13Model: 128);
        transport.queuePaletteHydrationResponses();

        final bengle = Bengle(transport: transport);
        await bengle.onConnect();
        await transport.completeNativeShapeConnectRead();

        final preFwWrites = transport.writes.length;

        try {
          await bengle
              .updateFirmware(Uint8List(16), onProgress: (_) {})
              .timeout(const Duration(seconds: 1));
        } on TimeoutException catch (_) {}

        final fwWrites = transport.writes.sublist(preFwWrites);
        expect(
          fwWrites.length,
          greaterThanOrEqualTo(2),
          reason: 'expected at least the sleeping + fwUpgrade writes',
        );
        expect(fwWrites[0].characteristicUUID, Endpoint.requestedState.uuid);
        expect(
          fwWrites[0].data[0],
          De1StateEnum.fromMachineState(MachineState.sleeping).hexValue,
        );
        expect(fwWrites[1].characteristicUUID, Endpoint.requestedState.uuid);
        expect(
          fwWrites[1].data[0],
          0x16,
          reason: 'second prelude write must be fwUpgrade (0x16)',
        );
        expect(
          fwWrites[1].data[0],
          De1StateEnum.fromMachineState(MachineState.fwUpgrade).hexValue,
        );
      },
    );
  });
}
