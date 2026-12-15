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

final _stateWrite = '<${Endpoint.requestedState.representation}>';
final _mapWrite = '<${Endpoint.fwMapRequest.representation}>';

String _stateCommand(MachineState state) =>
    '$_stateWrite${De1StateEnum.fromMachineState(state).hexValue.toRadixString(16).padLeft(2, '0')}';

final _sleep = _stateCommand(MachineState.sleeping);
final _fwUpgrade = _stateCommand(MachineState.fwUpgrade);

bool _isErase(String command) =>
    command.startsWith(_mapWrite) &&
    command.substring(_mapWrite.length + 4, _mapWrite.length + 6) == '01';

bool _isSubscribeLine(String command) =>
    command.startsWith('<+') || command.startsWith('<-');

final class _UpdateModeSerialTransport extends ProfileUploadSerialTransport {
  bool failErase = false;
  Completer<void>? eraseHold;
  bool failExitSleep = false;
  bool inUpdateMode = false;
  final List<String> subscribeLinesInUpdateMode = [];
  final List<String> stateRequests = [];

  @override
  Future<void> writeCommand(String command) async {
    if (command.startsWith(_stateWrite)) {
      stateRequests.add(command);
      if (failExitSleep && inUpdateMode && command == _sleep) {
        throw StateError('sleep write failed');
      }
      inUpdateMode = command == _fwUpgrade;
    } else if (inUpdateMode && _isSubscribeLine(command)) {
      subscribeLinesInUpdateMode.add(command);
    }
    final hold = eraseHold;
    if (hold != null && _isErase(command)) {
      await hold.future;
      throw StateError('erase write failed');
    }
    if (failErase && _isErase(command)) {
      throw StateError('erase write failed');
    }
    await super.writeCommand(command);
  }
}

Future<(Bengle, _UpdateModeSerialTransport)> _connectedBengle() async {
  final transport = _UpdateModeSerialTransport();
  transport.mmrValues[MMRItem.v13Model.address] = 128;
  transport.mmrValues[MMRItem.serialN.address] = 42;
  transport.mmrValues[MMRItem.cpuFirmwareBuild.address] = 1300;
  final machine = Bengle(transport: transport);
  addTearDown(machine.dispose);
  await machine.onConnect();
  transport.writes.clear();
  transport.stateRequests.clear();
  return (machine, transport);
}

Future<Object?> _failure(Future<void> upload) => upload
    .then<Object?>((_) => null, onError: (Object error) => error)
    .timeout(const Duration(seconds: 5));

Future<void> _upload(Bengle machine, {FirmwareManagedPreEraseGuard? guard}) =>
    machine.updateFirmwareManaged(
      Uint8List(32),
      onProgress: (_) {},
      dispatchCheck: (_) {},
      guard: guard ?? (_) {},
    );

void main() {
  group('a managed Bengle upload that fails after the update-mode '
      'request', () {
    test('a failed erase write ends update mode with one sleep, and no '
        'subscribe line goes out in update mode', () async {
      final (machine, transport) = await _connectedBengle();
      transport.failErase = true;

      expect(await _failure(_upload(machine)), isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 5500));

      expect(transport.subscribeLinesInUpdateMode, isEmpty);
      expect(transport.stateRequests, [_sleep, _fwUpgrade, _sleep]);
      expect(transport.inUpdateMode, isFalse);
      expect(transport.writes, contains('<+N>'));
    });

    test('an erase refused by the guard ends update mode with one '
        'sleep', () async {
      final (machine, transport) = await _connectedBengle();

      final failure = await _failure(
        _upload(
          machine,
          guard: (_) => throw const FirmwareManagedPreEraseRejected(
            FirmwareManagedPreEraseRejection.cancelled,
            'refused at the erase boundary',
          ),
        ),
      );

      expect(failure, isA<FirmwareManagedPreEraseRejected>());
      expect(transport.stateRequests, [_sleep, _fwUpgrade, _sleep]);
      expect(transport.writes.where((w) => w.startsWith(_mapWrite)), isEmpty);
      expect(transport.subscribeLinesInUpdateMode, isEmpty);
    });

    test('a failed exit sleep is not retried and keeps the upload '
        'error', () async {
      final (machine, transport) = await _connectedBengle();
      transport.failErase = true;
      transport.failExitSleep = true;

      final failure = await _failure(_upload(machine));
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(
        failure,
        isA<Object>().having((e) => '$e', 'text', contains('erase')),
      );
      expect(transport.stateRequests, [_sleep, _fwUpgrade, _sleep]);
    });

    test('a cancel sends one sleep, not a second one from the failure '
        'path', () async {
      final (machine, transport) = await _connectedBengle();

      final failure = _failure(_upload(machine));
      while (!transport.writes.any(_isErase)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await machine.cancelFirmwareUpload();

      expect(await failure, isA<FirmwareUpdateCancelledException>());
      expect(transport.stateRequests, [_sleep, _fwUpgrade, _sleep]);
    });
  });

  test(
    'a cancel during a held erase that then fails sends one sleep',
    () async {
      final (machine, transport) = await _connectedBengle();
      final hold = transport.eraseHold = Completer<void>();

      final failure = _failure(_upload(machine));
      while (transport.stateRequests.length < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final cancel = machine.cancelFirmwareUpload();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      hold.complete();
      await cancel;

      expect(await failure, isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(transport.stateRequests, [_sleep, _fwUpgrade, _sleep]);
    },
  );

  group('a non-managed Bengle upload', () {
    test('a failed erase write ends update mode with one sleep', () async {
      final (machine, transport) = await _connectedBengle();
      transport.failErase = true;

      expect(
        await _failure(
          machine.updateFirmware(Uint8List(32), onProgress: (_) {}),
        ),
        isNotNull,
      );

      expect(transport.stateRequests, [_sleep, _fwUpgrade, _sleep]);
      expect(transport.inUpdateMode, isFalse);
      expect(transport.subscribeLinesInUpdateMode, isEmpty);
    });

    test('a cancel during the update-mode delay sends no update-mode '
        'request', () async {
      final (machine, transport) = await _connectedBengle();

      final failure = _failure(
        machine.updateFirmware(Uint8List(32), onProgress: (_) {}),
      );
      while (transport.stateRequests.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await machine.cancelFirmwareUpload();

      expect(await failure, isA<FirmwareUpdateCancelledException>());
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(transport.stateRequests, [_sleep, _sleep]);
      expect(transport.inUpdateMode, isFalse);
    });
  });

  group('a Bengle upload that reaches verification', () {
    final eraseBusy = Uint8List.fromList([0, 0, 1, 1, 0, 0, 0]);
    final eraseDone = Uint8List.fromList([0, 0, 0, 1, 0, 0, 0]);
    final verifyPending = Uint8List.fromList([0, 0, 0, 1, 0xff, 0xff, 0xff]);
    final verifySuccess = Uint8List.fromList([0, 0, 0, 1, 0xff, 0xff, 0xfd]);

    Future<(Bengle, FakeBleTransport)> connected() async {
      final transport = FakeBleTransport();
      addTearDown(transport.dispose);
      transport.queueOnConnectResponses(v13Model: 128);
      transport.queuePaletteHydrationResponses();
      final machine = Bengle(transport: transport);
      await machine.onConnect();
      await transport.completeNativeShapeConnectRead();
      transport.writes.clear();
      return (machine, transport);
    }

    List<int> states(FakeBleTransport transport) => [
      for (final w in transport.writes)
        if (w.characteristicUUID == Endpoint.requestedState.uuid) w.data.first,
    ];

    int code(MachineState state) =>
        De1StateEnum.fromMachineState(state).hexValue;

    test('a successful upload sends no exit sleep', () async {
      final (machine, transport) = await connected();
      for (final reply in [
        eraseBusy,
        eraseDone,
        verifyPending,
        verifySuccess,
      ]) {
        transport.queueRead(Endpoint.fwMapRequest.uuid, reply);
      }

      await machine
          .updateFirmware(Uint8List(16), onProgress: (_) {})
          .timeout(const Duration(seconds: 5));

      expect(states(transport), [
        code(MachineState.sleeping),
        code(MachineState.fwUpgrade),
      ]);
    });

    test('a failed verification ends update mode with one sleep', () async {
      final (machine, transport) = await connected();
      for (final reply in [eraseBusy, eraseDone, verifyPending, eraseDone]) {
        transport.queueRead(Endpoint.fwMapRequest.uuid, reply);
      }

      expect(
        await _failure(
          machine.updateFirmware(Uint8List(16), onProgress: (_) {}),
        ),
        isA<StateError>(),
      );
      expect(states(transport), [
        code(MachineState.sleeping),
        code(MachineState.fwUpgrade),
        code(MachineState.sleeping),
      ]);
    });
  });

  test('a failure before the update-mode request sends no extra '
      'sleep', () async {
    final (machine, transport) = await _connectedBengle();
    var checks = 0;

    final failure = await _failure(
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
        guard: (_) {},
      ),
    );

    expect(failure, isA<FirmwareManagedPreEraseRejected>());
    expect(transport.stateRequests, [_sleep]);
  });
}
