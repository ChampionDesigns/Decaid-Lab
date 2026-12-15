import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:reaprime/src/services/firmware/firmware_managed_apply.dart';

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
