import 'dart:async';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:reaprime/src/controllers/connection_error.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/device/de1_interface.dart';
import 'package:reaprime/src/models/device/de1_rawmessage.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/profile_upload_safety.dart';
import 'package:reaprime/src/models/device/raw_profile_write_counter.dart';
import 'package:reaprime/src/models/errors.dart';

class WorkflowDeviceSync {
  WorkflowDeviceSync({
    required WorkflowController workflowController,
    required De1Controller de1Controller,
    this.retryDelays = const [
      Duration(seconds: 3),
      Duration(seconds: 10),
      Duration(seconds: 30),
    ],
    this.onUploadError,
    this.onUploadErrorCleared,
  }) : _workflow = workflowController,
       _de1 = de1Controller {
    _workflow.addListener(_onChange);
    _de1Sub = _de1.de1.listen(_onDe1Change);
    _initSettledSub = _de1.initSettled.listen(_onInitSettled);
  }

  final WorkflowController _workflow;
  final De1Controller _de1;
  final Logger _log = Logger('WorkflowDeviceSync');

  final List<Duration> retryDelays;

  final void Function(ConnectionError error)? onUploadError;

  final void Function()? onUploadErrorCleared;

  Profile? _lastPushedProfile;
  int _lastPushedRawWrites = 0;
  Profile? _desiredProfile;
  ({Profile profile, Profile workflowProfile})? _heldDirect;

  /// The profile the connected machine PERMANENTLY refused — a
  /// [ProfileModeUnsupportedException] (missing capability, or not a Bengle).
  /// Unlike a transient BLE-write failure, retrying can never succeed for the
  /// current connection, so the drain parks on it (no retry timer) and skips
  /// re-attempting the same profile. Cleared when the workflow profile changes
  /// ([_onChange]), the machine reconnects ([_onInitSettled]) or disconnects
  /// ([_onDe1Change]) — any may resolve the refusal (a different profile, or a
  /// reconnect to firmware that now advertises the capability, which the
  /// reconnect push re-drives).
  Profile? _refusedProfile;

  bool _uploading = false;
  Timer? _retryTimer;
  int _attempt = 0;

  bool _errorSurfaced = false;
  bool _refusalSurfaced = false;
  bool _disposed = false;

  static const int _retryLogHeartbeat = 10;

  int _generation = 0;

  StreamSubscription<De1Interface?>? _de1Sub;
  StreamSubscription<int?>? _initSettledSub;
  StreamSubscription<De1RawMessage>? _rawWriteSub;
  int _rawProfileWrites = 0;
  StreamSubscription<bool>? _uploadSafeSub;
  bool _uploadSafe = false;
  bool _uploadHeld = false;

  void _onChange() {
    final next = _workflow.currentWorkflow.profile;
    final direct = _heldDirect;
    if (direct != null && next == direct.workflowProfile) return;
    _heldDirect = null;
    if (next == _desiredProfile) {
      return;
    }
    _want(next);
  }

  /// Takes a profile that a client sent directly to the machine, when a shot
  /// runs. It replaces an upload that waits, and goes out when the shot ends.
  /// Returns false when the caller can upload now.
  bool holdDirectUpload(Profile profile) {
    if (_uploadSafe) return false;
    _heldDirect = (
      profile: profile,
      workflowProfile: _workflow.currentWorkflow.profile,
    );
    _lastPushedProfile = null;
    _want(profile);
    return true;
  }

  void _want(Profile profile) {
    _desiredProfile = profile;
    _attempt = 0;
    _refusedProfile = null;
    _cancelRetry();
    unawaited(_drain());
  }

  void _onInitSettled(int? generation) {
    if (generation == null || generation != _generation) return;
    _lastPushedProfile = null;
    _desiredProfile = _heldDirect?.profile ?? _workflow.currentWorkflow.profile;
    _attempt = 0;
    _refusedProfile = null;
    _cancelRetry();
    unawaited(_drain());
  }

  Future<void> _drain() async {
    if (_uploading) return;
    _uploading = true;
    final generation = _generation;
    try {
      while (generation == _generation) {
        final profile = _desiredProfile;
        if (profile == null || _isOnMachine(profile)) {
          _desiredProfile = null;
          return;
        }
        if (profile == _refusedProfile) {
          return;
        }
        if (!_uploadSafe) {
          _uploadHeld = true;
          _log.info('Profile upload held until the machine can take it');
          return;
        }
        try {
          final rawWritesBefore = _rawWrites();
          await _de1.runDeviceWrite((device) => device.setProfile(profile));
          if (generation != _generation) return;
          final rawWritesAfter = _rawWrites();
          final sent = _workflowProfileCoveredBy(profile);
          _lastPushedProfile = rawWritesBefore == rawWritesAfter ? sent : null;
          _lastPushedRawWrites = rawWritesAfter;
          _attempt = 0;
          if (_errorSurfaced) {
            _errorSurfaced = false;
            _refusalSurfaced = false;
            onUploadErrorCleared?.call();
          }
        } on ProfileModeUnsupportedException catch (e) {
          if (generation != _generation) return;
          _refusedProfile = profile;
          _lastPushedProfile = null;
          _log.warning('setProfile refused by the machine model: ${e.message}');
          _surfaceRefusal(e);
          continue;
        } on DeviceNotConnectedException {
          _log.fine('DE1 not connected; skipping profile push');
          return;
        } catch (e, st) {
          if (generation != _generation) return;
          _lastPushedProfile = null;
          final delay = _scheduleRetry(generation);
          final message =
              'setProfile failed (attempt $_attempt); retrying in '
              '${delay.inMilliseconds}ms';
          if (_attempt <= retryDelays.length ||
              _attempt % _retryLogHeartbeat == 0) {
            _log.warning(message, e, st);
          } else {
            _log.fine(message, e);
          }
          if (!_errorSurfaced || _refusalSurfaced) {
            _errorSurfaced = true;
            _refusalSurfaced = false;
            onUploadError?.call(
              ConnectionError(
                kind: ConnectionErrorKind.profileUploadFailed,
                severity: ConnectionErrorSeverity.warning,
                timestamp: DateTime.now().toUtc(),
                deviceId: _de1.connectedDe1OrNull?.deviceId,
                deviceName: _de1.connectedDe1OrNull?.name,
                message:
                    'Profile upload to the machine failed; '
                    'retrying automatically',
              ),
            );
          }
          return;
        }
      }
    } finally {
      _uploading = false;
      if (!_disposed && generation != _generation && _desiredProfile != null) {
        unawaited(_drain());
      }
    }
  }

  Profile _workflowProfileCoveredBy(Profile sent) {
    final direct = _heldDirect;
    if (direct == null || direct.profile != sent) return sent;
    _heldDirect = null;
    _desiredProfile = null;
    return direct.workflowProfile;
  }

  int _rawWrites() =>
      _rawProfileWrites + rawProfileWritesOf(_de1.connectedDe1OrNull);

  bool _isOnMachine(Profile profile) =>
      profile == _lastPushedProfile && _lastPushedRawWrites == _rawWrites();

  void _surfaceRefusal(ProfileModeUnsupportedException refusal) {
    _errorSurfaced = true;
    _refusalSurfaced = true;
    onUploadError?.call(
      ConnectionError(
        kind: ConnectionErrorKind.profileUploadFailed,
        severity: ConnectionErrorSeverity.warning,
        timestamp: DateTime.now().toUtc(),
        deviceId: _de1.connectedDe1OrNull?.deviceId,
        deviceName: _de1.connectedDe1OrNull?.name,
        message: 'Profile not sent to the machine: ${refusal.message}',
      ),
    );
  }

  Duration _scheduleRetry(int generation) {
    final delay = retryDelays[min(_attempt, retryDelays.length - 1)];
    _attempt++;
    _retryTimer = Timer(delay, () {
      if (generation != _generation) return;
      unawaited(_drain());
    });
    return delay;
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  void _watchRawProfileWrites(De1Interface? device) {
    _rawWriteSub?.cancel();
    _rawWriteSub = device?.rawOutStream.where(_isRawProfileWrite).listen((_) {
      _rawProfileWrites++;
      _lastPushedProfile = null;
    }, onError: (Object _) {});
  }

  void _watchUploadSafety(De1Interface? device) {
    _uploadSafeSub?.cancel();
    _uploadSafeSub = null;
    _uploadSafe = false;
    _uploadHeld = false;
    if (device == null) return;
    _uploadSafeSub = profileUploadSafe(device).listen((safe) {
      _uploadSafe = safe;
      if (!safe || !_uploadHeld) return;
      _uploadHeld = false;
      unawaited(_drain());
    }, onError: (Object _) {});
  }

  static bool _isRawProfileWrite(De1RawMessage message) {
    if (message.operation != De1RawOperationType.write) return false;
    final endpoint = Endpoint.fromUuid(message.characteristicUUID);
    return endpoint == Endpoint.headerWrite || endpoint == Endpoint.frameWrite;
  }

  void _onDe1Change(De1Interface? device) {
    _watchRawProfileWrites(device);
    _watchUploadSafety(device);
    _heldDirect = null;
    if (device == null) {
      _generation++;
      _cancelRetry();
      _desiredProfile = null;
      _lastPushedProfile = null;
      _refusedProfile = null;
      _attempt = 0;
      if (_errorSurfaced) {
        _errorSurfaced = false;
        _refusalSurfaced = false;
        onUploadErrorCleared?.call();
      }
      return;
    }
    _generation = _de1.connectionGeneration;
  }

  void dispose() {
    _workflow.removeListener(_onChange);
    _disposed = true;
    _generation++;
    _cancelRetry();
    _de1Sub?.cancel();
    _de1Sub = null;
    _initSettledSub?.cancel();
    _initSettledSub = null;
    _rawWriteSub?.cancel();
    _rawWriteSub = null;
    _watchUploadSafety(null);
    if (_errorSurfaced) {
      _errorSurfaced = false;
      _refusalSurfaced = false;
      onUploadErrorCleared?.call();
    }
  }
}
