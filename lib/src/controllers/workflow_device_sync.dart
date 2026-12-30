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

  /// The profile on the machine, and the workflow profile that needs no upload
  /// because of it. They differ after a direct upload.
  ({Profile? profile, Profile? workflowProfile, int rawWrites})? _onMachine;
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
  bool _connectUploadDue = false;
  final _profileWaitEnds = StreamController<void>.broadcast();

  /// True while a shot runs and another profile waits for its end. A value that
  /// belongs to that profile must wait too.
  bool get profileWaits =>
      !_uploadSafe &&
      (_connectUploadDue ||
          (_desiredProfile != null &&
              !_desiredProfile!.runsAs(_refusedProfile)));

  Stream<void> get profileWaitEnds => _profileWaitEnds.stream;

  void _reportWaitEnd() {
    if (!profileWaits && !_profileWaitEnds.isClosed) _profileWaitEnds.add(null);
  }

  void _onChange() {
    final next = _workflow.currentWorkflow.profile;
    final direct = _heldDirect;
    if (direct != null && next.runsAs(direct.workflowProfile)) return;
    _heldDirect = null;
    if (next.runsAs(_desiredProfile)) {
      if (direct != null) unawaited(_drain());
      return;
    }
    _want(next);
  }

  /// Sends a profile that a client posted. Returns true when a shot runs and
  /// the profile waits for its end. Then it replaces an upload that waits.
  Future<bool> uploadDirect(Profile profile) async {
    if (!_uploadSafe) {
      final alreadyOnMachine = profile.runsAs(_knownOnMachine?.profile);
      if (alreadyOnMachine && !profileWaits) return false;
      _heldDirect = (
        profile: profile,
        workflowProfile: _workflow.currentWorkflow.profile,
      );
      _want(profile);
      return !alreadyOnMachine;
    }
    final generation = _generation;
    final rawWritesBefore = _rawWrites();
    var sent = false;
    try {
      await _de1.runDeviceWrite((device) => device.setProfile(profile));
      sent = true;
    } finally {
      if (generation == _generation) {
        final covered = _knownOnMachine?.workflowProfile;
        _recordOnMachine(sent ? profile : null, covered, rawWritesBefore);
      }
    }
    return false;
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
    _connectUploadDue = false;
    _onMachine = null;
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
        if (profile == null) return;
        if (_isOnMachine(profile)) {
          if (_directAwaitsItsWorkflow) {
            _uploadHeld = true;
            return;
          }
          _settleOnMachine(profile);
          return;
        }
        if (profile.runsAs(_refusedProfile)) {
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
          final covered = _workflowProfileCoveredBy(profile);
          _recordOnMachine(profile, covered, rawWritesBefore);
          _attempt = 0;
          if (_errorSurfaced) {
            _errorSurfaced = false;
            _refusalSurfaced = false;
            onUploadErrorCleared?.call();
          }
        } on ProfileModeUnsupportedException catch (e) {
          if (generation != _generation) return;
          _refusedProfile = profile;
          _onMachine = null;
          _log.warning('setProfile refused by the machine model: ${e.message}');
          _surfaceRefusal(e);
          continue;
        } on DeviceNotConnectedException {
          _log.fine('DE1 not connected; skipping profile push');
          return;
        } catch (e, st) {
          if (generation != _generation) return;
          _onMachine = null;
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
      _reportWaitEnd();
    }
  }

  /// A client that returns to the profile of the running shot posts it first
  /// and sends its workflow after that. Until then the workflow, with its
  /// values, is still the one that waits.
  bool get _directAwaitsItsWorkflow {
    final direct = _heldDirect;
    return !_uploadSafe &&
        direct != null &&
        !direct.profile.runsAs(direct.workflowProfile);
  }

  void _settleOnMachine(Profile profile) {
    final known = _onMachine!;
    if (profile.runsAs(known.profile)) {
      _onMachine = (
        profile: profile,
        workflowProfile: _heldDirect?.workflowProfile ?? profile,
        rawWrites: known.rawWrites,
      );
    }
    _heldDirect = null;
    _desiredProfile = null;
  }

  void _recordOnMachine(
    Profile? profile,
    Profile? workflowProfile,
    int rawWritesBefore,
  ) {
    final rawWrites = _rawWrites();
    _onMachine = rawWrites != rawWritesBefore
        ? null
        : (
            profile: profile,
            workflowProfile: workflowProfile,
            rawWrites: rawWrites,
          );
  }

  Profile _workflowProfileCoveredBy(Profile sent) {
    final direct = _heldDirect;
    if (direct == null || !sent.runsAs(direct.profile)) return sent;
    _heldDirect = null;
    _desiredProfile = null;
    return direct.workflowProfile;
  }

  int _rawWrites() =>
      _rawProfileWrites + rawProfileWritesOf(_de1.connectedDe1OrNull);

  ({Profile? profile, Profile? workflowProfile, int rawWrites})?
  get _knownOnMachine =>
      _onMachine?.rawWrites == _rawWrites() ? _onMachine : null;

  bool _isOnMachine(Profile profile) {
    final known = _knownOnMachine;
    return known != null &&
        (profile.runsAs(known.profile) ||
            (_heldDirect == null && profile.runsAs(known.workflowProfile)));
  }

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
      _onMachine = null;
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
      if (!safe) return;
      if (_uploadHeld) {
        _uploadHeld = false;
        unawaited(_drain());
      }
      _reportWaitEnd();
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
    _connectUploadDue = device != null;
    _onMachine = null;
    if (device == null) {
      _generation++;
      _cancelRetry();
      _desiredProfile = null;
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
    _profileWaitEnds.close();
    if (_errorSurfaced) {
      _errorSurfaced = false;
      _refusalSurfaced = false;
      onUploadErrorCleared?.call();
    }
  }
}
