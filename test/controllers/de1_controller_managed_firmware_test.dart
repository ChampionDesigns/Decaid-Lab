import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/models/device/de1_interface.dart';
import 'package:reaprime/src/models/device/device.dart';
import 'package:reaprime/src/models/device/managed_firmware_upload.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:reaprime/src/services/firmware/firmware_managed_apply.dart';
import 'package:reaprime/src/services/firmware/firmware_managed_session.dart';

import '../helpers/mock_device_discovery_service.dart';
import '../helpers/test_de1.dart';

final class _UnguardedTestDe1 extends TestDe1 {
  var legacyUploads = 0;
  var cancelCalls = 0;

  @override
  Future<void> updateFirmware(
    Uint8List fwImage, {
    required void Function(double progress) onProgress,
  }) async {
    legacyUploads++;
  }

  @override
  Future<void> cancelFirmwareUpload() async {
    cancelCalls++;
  }
}

FirmwareManagedEraseBoundary _sessionBoundary(String sessionId) =>
    FirmwareManagedEraseBoundary(
      sessionId: sessionId,
      connectionGeneration: 1,
      durableMachineId: '12345',
    );

final class _ManagedTestDe1 extends TestDe1
    implements ManagedFirmwareUploadCapability {
  var legacyUploads = 0;
  var managedUploads = 0;
  var cancelCalls = 0;
  var guardApprovals = 0;
  var cancelled = false;
  var ignoresCancel = false;
  Completer<void>? managedStarted;
  Completer<void>? managedRelease;

  @override
  FirmwareManagedEraseBoundary? managedFirmwareBoundary = _sessionBoundary(
    'managed-test-session',
  );

  @override
  Future<void> updateFirmware(
    Uint8List fwImage, {
    required void Function(double progress) onProgress,
  }) async {
    legacyUploads++;
  }

  @override
  Future<void> updateFirmwareManaged(
    Uint8List fwImage, {
    required void Function(double progress) onProgress,
    required FirmwareManagedPreEraseGuard guard,
    required FirmwareManagedDispatchCheck dispatchCheck,
  }) async {
    managedUploads++;
    managedStarted?.complete();
    await managedRelease?.future;
    if (cancelled) throw const FirmwareUpdateCancelledException();
    guard(managedFirmwareBoundary!);
    guardApprovals++;
  }

  @override
  Future<void> cancelFirmwareUpload() async {
    cancelCalls++;
    if (ignoresCancel) return;
    cancelled = true;
    final release = managedRelease;
    if (release != null && !release.isCompleted) release.complete();
  }
}

De1ShotSettings _shotSettings() => De1ShotSettings(
  steamSetting: 0,
  targetSteamTemp: 150,
  targetSteamDuration: 30,
  targetHotWaterTemp: 75,
  targetHotWaterVolume: 50,
  targetHotWaterDuration: 30,
  targetShotVolume: 36,
  groupTemp: 94,
);

Future<void> _connect(De1Controller controller, TestDe1 machine) async {
  await controller.connectToDe1(machine);
  machine.emitShotSettings(_shotSettings());
  await controller.initSettled.firstWhere((generation) => generation != null);
}

void main() {
  late DeviceController devices;
  late De1Controller controller;

  setUp(() async {
    devices = DeviceController([MockDeviceDiscoveryService()]);
    await devices.initialize();
    controller = De1Controller(controller: devices, maxPendingDeviceWrites: 3);
  });

  tearDown(() async {
    await controller.dispose();
    devices.dispose();
  });

  group('managed firmware upload entrypoint', () {
    test(
      'refuses a device without the capability and dispatches nothing',
      () async {
        final machine = _UnguardedTestDe1();
        await _connect(controller, machine);

        expect(
          () => controller.updateFirmwareManaged(
            Uint8List(16),
            onProgress: (_) {},
            dispatchCheck: (_) {},
            guard: (_) {},
          ),
          throwsA(isA<ManagedFirmwareUploadUnsupportedException>()),
        );
        expect(machine.legacyUploads, 0);
        expect(controller.pendingDeviceWriteCount, 0);
      },
    );

    test('legacy uploads keep using the unguarded path', () async {
      final machine = _ManagedTestDe1();
      await _connect(controller, machine);

      await controller.updateFirmware(Uint8List(16), onProgress: (_) {});

      expect(machine.legacyUploads, 1);
      expect(machine.managedUploads, 0);
    });

    test(
      'the guarded upload reuses the exclusive device-write queue',
      () async {
        final machine = _ManagedTestDe1();
        await _connect(controller, machine);
        final ordinaryRelease = Completer<void>();
        final ordinaryStarted = Completer<void>();
        final ordinary = controller.runDeviceWrite((_) async {
          ordinaryStarted.complete();
          await ordinaryRelease.future;
        });
        await ordinaryStarted.future;

        machine.managedStarted = Completer<void>();
        machine.managedRelease = Completer<void>();
        final managed = controller
            .updateFirmwareManaged(
              Uint8List(16),
              onProgress: (_) {},
              dispatchCheck: (_) {},
              guard: (_) {},
            )
            .done;
        var laterStarted = false;
        final later = controller.runDeviceWrite((_) async {
          laterStarted = true;
        });

        expect(machine.managedStarted!.isCompleted, isFalse);
        ordinaryRelease.complete();
        await ordinary;
        await machine.managedStarted!.future;
        expect(laterStarted, isFalse);

        machine.managedRelease!.complete();
        await Future.wait([managed, later]);

        expect(machine.managedUploads, 1);
        expect(machine.legacyUploads, 0);
        expect(laterStarted, isTrue);
      },
    );

    test('a queued guarded upload fails closed after a disconnect', () async {
      final machine = _ManagedTestDe1();
      await _connect(controller, machine);
      final ordinaryRelease = Completer<void>();
      final ordinaryStarted = Completer<void>();
      final ordinary = controller.runDeviceWrite((_) async {
        ordinaryStarted.complete();
        await ordinaryRelease.future;
      });
      await ordinaryStarted.future;

      machine.managedStarted = Completer<void>();
      final managed = controller
          .updateFirmwareManaged(
            Uint8List(16),
            onProgress: (_) {},
            dispatchCheck: (_) {},
            guard: (_) {},
          )
          .done;
      final failure = expectLater(
        managed,
        throwsA(
          isA<FirmwareUpdateStageException>()
              .having((error) => error.stage, 'stage', 'controller')
              .having((error) => error.cause, 'cause', isA<StateError>()),
        ),
      );
      final ordinaryFailure = expectLater(ordinary, throwsA(isA<StateError>()));

      machine.setConnectionState(ConnectionState.disconnected);
      await Future<void>.delayed(Duration.zero);
      ordinaryRelease.complete();
      await ordinaryFailure;
      await failure;

      expect(machine.managedStarted!.isCompleted, isFalse);
      expect(machine.managedUploads, 0);
      expect(controller.pendingDeviceWriteCount, 0);
    });

    test('a queued guarded upload can be cancelled before it starts', () async {
      final machine = _ManagedTestDe1();
      await _connect(controller, machine);
      final ordinaryRelease = Completer<void>();
      final ordinaryStarted = Completer<void>();
      final ordinary = controller.runDeviceWrite((_) async {
        ordinaryStarted.complete();
        await ordinaryRelease.future;
      });
      await ordinaryStarted.future;

      machine.managedStarted = Completer<void>();
      final managed = controller
          .updateFirmwareManaged(
            Uint8List(16),
            onProgress: (_) {},
            dispatchCheck: (_) {},
            guard: (_) {},
          )
          .done;
      final failure = expectLater(
        managed,
        throwsA(isA<FirmwareUpdateCancelledException>()),
      );

      await controller.cancelFirmwareUpload();
      await failure;
      expect(machine.cancelCalls, 0);
      expect(machine.managedStarted!.isCompleted, isFalse);

      ordinaryRelease.complete();
      await ordinary;
      expect(machine.managedUploads, 0);
    });

    test(
      'a queued guarded upload rechecks its caller at the queue front',
      () async {
        final machine = _ManagedTestDe1();
        await _connect(controller, machine);
        final ordinaryRelease = Completer<void>();
        final ordinaryStarted = Completer<void>();
        final ordinary = controller.runDeviceWrite((_) async {
          ordinaryStarted.complete();
          await ordinaryRelease.future;
        });
        await ordinaryStarted.future;

        var idle = true;
        final checkedDevices = <De1Interface>[];
        var onStartCalls = 0;
        final managed = controller
            .updateFirmwareManaged(
              Uint8List(16),
              onProgress: (_) {},
              dispatchCheck: (_) {},
              guard: (_) {},
              onStart: () => onStartCalls++,
              beforeStart: (device) {
                checkedDevices.add(device);
                if (!idle) throw StateError('machine is not idle');
              },
            )
            .done;
        final failure = expectLater(managed, throwsA(isA<StateError>()));

        expect(checkedDevices, isEmpty, reason: 'not checked while queued');
        idle = false;
        ordinaryRelease.complete();
        await ordinary;
        await failure;

        expect(checkedDevices, [same(machine)]);
        expect(onStartCalls, 0);
        expect(machine.managedUploads, 0);
        expect(controller.pendingDeviceWriteCount, 0);
      },
    );

    test('a passing queue-front recheck starts the guarded upload', () async {
      final machine = _ManagedTestDe1();
      await _connect(controller, machine);
      var checks = 0;

      await controller
          .updateFirmwareManaged(
            Uint8List(16),
            onProgress: (_) {},
            dispatchCheck: (_) {},
            guard: (_) {},
            beforeStart: (_) => checks++,
          )
          .done;

      expect(checks, 1);
      expect(machine.managedUploads, 1);
      expect(machine.guardApprovals, 1);
    });

    test(
      'an apply-level refusal at the queue front reaches no device and keeps '
      'the erase approval unused',
      () async {
        final machine = _ManagedTestDe1();
        await _connect(controller, machine);
        final ordinaryRelease = Completer<void>();
        final ordinaryStarted = Completer<void>();
        final ordinary = controller.runDeviceWrite((_) async {
          ordinaryStarted.complete();
          await ordinaryRelease.future;
        });
        await ordinaryStarted.future;

        var applyCancelled = false;
        final checkedBoundaries = <FirmwareManagedEraseBoundary>[];
        var guardCalls = 0;
        var onStartCalls = 0;
        final managed = controller
            .updateFirmwareManaged(
              Uint8List(16),
              onProgress: (_) {},
              guard: (_) => guardCalls++,
              onStart: () => onStartCalls++,
              dispatchCheck: (boundary) {
                checkedBoundaries.add(boundary);
                if (applyCancelled) {
                  throw const FirmwareManagedPreEraseRejected(
                    FirmwareManagedPreEraseRejection.cancelled,
                    'the apply was cancelled',
                  );
                }
              },
            )
            .done;
        final failure = expectLater(
          managed,
          throwsA(
            isA<FirmwareManagedPreEraseRejected>().having(
              (error) => error.reason,
              'reason',
              FirmwareManagedPreEraseRejection.cancelled,
            ),
          ),
        );

        expect(checkedBoundaries, isEmpty, reason: 'not checked while queued');
        applyCancelled = true;
        ordinaryRelease.complete();
        await ordinary;
        await failure;

        expect(checkedBoundaries, hasLength(1));
        expect(
          checkedBoundaries.single.sessionId,
          machine.managedFirmwareBoundary!.sessionId,
        );
        expect(guardCalls, 0);
        expect(onStartCalls, 0);
        expect(machine.managedUploads, 0);
        expect(controller.pendingDeviceWriteCount, 0);
      },
    );

    test(
      'a guarded upload cancelled at the queue front reaches no device',
      () async {
        final machine = _ManagedTestDe1();
        await _connect(controller, machine);
        final ordinaryRelease = Completer<void>();
        final ordinaryStarted = Completer<void>();
        final ordinary = controller.runDeviceWrite((_) async {
          ordinaryStarted.complete();
          await ordinaryRelease.future;
        });
        await ordinaryStarted.future;

        late FirmwareManagedUploadAdmission admission;
        admission = controller.updateFirmwareManaged(
          Uint8List(16),
          onProgress: (_) {},
          dispatchCheck: (_) {},
          guard: (_) {},
          beforeStart: (_) => admission.cancel(),
        );
        final failure = expectLater(
          admission.done,
          throwsA(isA<FirmwareManagedPreEraseRejected>()),
        );
        ordinaryRelease.complete();
        await ordinary;
        await failure;

        expect(machine.managedUploads, 0);
      },
    );

    test(
      'a queued guarded upload never starts on a replaced session',
      () async {
        final machine = _ManagedTestDe1();
        await _connect(controller, machine);
        final ordinaryRelease = Completer<void>();
        final ordinaryStarted = Completer<void>();
        final ordinary = controller.runDeviceWrite((_) async {
          ordinaryStarted.complete();
          await ordinaryRelease.future;
        });
        await ordinaryStarted.future;

        machine.managedStarted = Completer<void>();
        var onStartCalls = 0;
        final managed = controller
            .updateFirmwareManaged(
              Uint8List(16),
              onProgress: (_) {},
              dispatchCheck: (_) {},
              guard: (_) {},
              onStart: () => onStartCalls++,
            )
            .done;
        final failure = expectLater(managed, throwsA(isA<StateError>()));

        machine.managedFirmwareBoundary = _sessionBoundary(
          'replacement-session',
        );
        ordinaryRelease.complete();
        await ordinary;
        await failure;

        expect(onStartCalls, 0);
        expect(machine.managedUploads, 0);
        expect(machine.guardApprovals, 0);
        expect(controller.pendingDeviceWriteCount, 0);
      },
    );

    test('an armed guard cannot approve a replaced session', () async {
      final machine = _ManagedTestDe1();
      await _connect(controller, machine);
      machine.managedStarted = Completer<void>();
      machine.managedRelease = Completer<void>();
      var callerGuardCalls = 0;
      final managed = controller
          .updateFirmwareManaged(
            Uint8List(16),
            onProgress: (_) {},
            dispatchCheck: (_) {},
            guard: (_) => callerGuardCalls++,
          )
          .done;
      await machine.managedStarted!.future;
      expect(machine.managedUploads, 1);

      machine.managedFirmwareBoundary = _sessionBoundary('replacement-session');
      final failure = expectLater(
        managed,
        throwsA(
          isA<FirmwareManagedPreEraseRejected>().having(
            (error) => error.reason,
            'reason',
            FirmwareManagedPreEraseRejection.sessionMismatch,
          ),
        ),
      );
      machine.managedRelease!.complete();
      await failure;

      expect(callerGuardCalls, 0);
      expect(machine.guardApprovals, 0);
    });

    test('an armed guard cannot approve after a disconnect', () async {
      final machine = _ManagedTestDe1();
      await _connect(controller, machine);
      machine.managedStarted = Completer<void>();
      machine.managedRelease = Completer<void>();
      var callerGuardCalls = 0;
      final managed = controller
          .updateFirmwareManaged(
            Uint8List(16),
            onProgress: (_) {},
            dispatchCheck: (_) {},
            guard: (_) => callerGuardCalls++,
          )
          .done;
      await machine.managedStarted!.future;

      machine.setConnectionState(ConnectionState.disconnected);
      await Future<void>.delayed(Duration.zero);
      final failure = expectLater(
        managed,
        throwsA(
          isA<FirmwareManagedPreEraseRejected>().having(
            (error) => error.reason,
            'reason',
            FirmwareManagedPreEraseRejection.sessionMismatch,
          ),
        ),
      );
      machine.managedRelease!.complete();
      await failure;

      expect(callerGuardCalls, 0);
      expect(machine.guardApprovals, 0);
    });
  });

  group('operation-owned cancellation', () {
    test('an admission cancels its own queued upload', () async {
      final machine = _ManagedTestDe1();
      await _connect(controller, machine);
      final ordinaryRelease = Completer<void>();
      final ordinaryStarted = Completer<void>();
      final ordinary = controller.runDeviceWrite((_) async {
        ordinaryStarted.complete();
        await ordinaryRelease.future;
      });
      await ordinaryStarted.future;

      machine.managedStarted = Completer<void>();
      final admission = controller.updateFirmwareManaged(
        Uint8List(16),
        onProgress: (_) {},
        dispatchCheck: (_) {},
        guard: (_) {},
      );
      final failure = expectLater(
        admission.done,
        throwsA(isA<FirmwareUpdateCancelledException>()),
      );

      admission.cancel();
      await failure;

      expect(machine.cancelCalls, 0);
      expect(machine.managedStarted!.isCompleted, isFalse);
      ordinaryRelease.complete();
      await ordinary;
      expect(machine.managedUploads, 0);
      expect(controller.pendingDeviceWriteCount, 0);
    });

    test('an admission cancels its own started upload', () async {
      final machine = _ManagedTestDe1();
      await _connect(controller, machine);
      machine.managedStarted = Completer<void>();
      machine.managedRelease = Completer<void>();
      final admission = controller.updateFirmwareManaged(
        Uint8List(16),
        onProgress: (_) {},
        dispatchCheck: (_) {},
        guard: (_) {},
      );
      await machine.managedStarted!.future;
      final failure = expectLater(
        admission.done,
        throwsA(isA<FirmwareUpdateCancelledException>()),
      );

      admission.cancel();
      await failure;

      expect(machine.cancelCalls, 1);
      expect(machine.guardApprovals, 0);

      admission.cancel();
      expect(machine.cancelCalls, 1);
    });

    test(
      'an admission never cancels through a replaced transport session',
      () async {
        final machine = _ManagedTestDe1();
        await _connect(controller, machine);
        machine.managedStarted = Completer<void>();
        machine.managedRelease = Completer<void>();
        final admission = controller.updateFirmwareManaged(
          Uint8List(16),
          onProgress: (_) {},
          dispatchCheck: (_) {},
          guard: (_) {},
        );
        await machine.managedStarted!.future;

        machine.managedFirmwareBoundary = _sessionBoundary(
          'replacement-session',
        );
        final failure = expectLater(
          admission.done,
          throwsA(
            isA<FirmwareManagedPreEraseRejected>().having(
              (error) => error.reason,
              'reason',
              FirmwareManagedPreEraseRejection.cancelled,
            ),
          ),
        );

        admission.cancel();

        expect(machine.cancelCalls, 0);
        expect(machine.cancelled, isFalse);

        machine.managedRelease!.complete();
        await failure;

        expect(machine.guardApprovals, 0);

        await controller.cancelFirmwareUpload();
        expect(machine.cancelCalls, 1);
      },
    );

    test(
      'a pending cancellation blocks the erase the device still dispatches',
      () async {
        final machine = _ManagedTestDe1()..ignoresCancel = true;
        await _connect(controller, machine);
        machine.managedStarted = Completer<void>();
        machine.managedRelease = Completer<void>();
        var callerGuardCalls = 0;
        final admission = controller.updateFirmwareManaged(
          Uint8List(16),
          onProgress: (_) {},
          dispatchCheck: (_) {},
          guard: (_) => callerGuardCalls++,
        );
        await machine.managedStarted!.future;
        final failure = expectLater(
          admission.done,
          throwsA(
            isA<FirmwareManagedPreEraseRejected>().having(
              (error) => error.reason,
              'reason',
              FirmwareManagedPreEraseRejection.cancelled,
            ),
          ),
        );

        admission.cancel();
        expect(machine.cancelCalls, 1);
        expect(machine.cancelled, isFalse);

        machine.managedRelease!.complete();
        await failure;

        expect(callerGuardCalls, 0);
        expect(machine.guardApprovals, 0);
      },
    );

    test('a finished admission never cancels a later upload', () async {
      final machine = _ManagedTestDe1();
      await _connect(controller, machine);
      machine.managedStarted = Completer<void>();
      machine.managedRelease = Completer<void>();
      final admission = controller.updateFirmwareManaged(
        Uint8List(16),
        onProgress: (_) {},
        dispatchCheck: (_) {},
        guard: (_) {},
      );
      await machine.managedStarted!.future;
      machine.managedRelease!.complete();
      await admission.done;

      expect(machine.guardApprovals, 1);

      await controller.updateFirmware(Uint8List(16), onProgress: (_) {});
      admission.cancel();

      expect(machine.cancelCalls, 0);
      expect(machine.legacyUploads, 1);
      expect(machine.managedUploads, 1);
    });
  });
}
