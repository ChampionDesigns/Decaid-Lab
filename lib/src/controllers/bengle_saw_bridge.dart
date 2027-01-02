import 'dart:async';

import 'package:logging/logging.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/controllers/workflow_device_sync.dart';
import 'package:reaprime/src/models/device/bengle_interface.dart';
import 'package:reaprime/src/models/device/de1_interface.dart';
import 'package:reaprime/src/models/errors.dart';

class BengleSawBridge {
  BengleSawBridge({
    required WorkflowController workflowController,
    required De1Controller de1Controller,
    this._workflowDeviceSync,
    this.debounce = const Duration(milliseconds: 250),
  }) : _workflow = workflowController,
       _de1 = de1Controller {
    _lastPushed = _currentTargetYield();
    _workflow.addListener(_onWorkflowChange);
    _initSettledSub = _de1.initSettled.listen(_onInitSettled);
    _profileWaitSub = _workflowDeviceSync?.profileWaitEnds.listen(
      _onProfileWaitEnd,
    );
  }

  final WorkflowController _workflow;
  final De1Controller _de1;
  final WorkflowDeviceSync? _workflowDeviceSync;
  final Duration debounce;
  final Logger _log = Logger('BengleSawBridge');

  StreamSubscription<int?>? _initSettledSub;
  int? _settledGeneration;
  StreamSubscription<void>? _profileWaitSub;
  bool _heldWithProfile = false;
  Timer? _debounceTimer;
  Timer? _retryTimer;
  double? _lastPushed;
  int? _lastPushedGeneration;
  double? _desired;
  int? _desiredGeneration;
  double? _inFlight;
  bool _pushing = false;
  bool _restartAfterDrain = false;
  bool _disposed = false;

  double _currentTargetYield() =>
      _workflow.currentWorkflow.context?.targetYield ?? 0.0;

  void _onWorkflowChange() {
    final next = _currentTargetYield();
    final generation = _de1.connectionGeneration;
    if (next == _lastPushed &&
        _lastPushedGeneration == generation &&
        (_inFlight == null || _inFlight == next)) {
      _desired = null;
      _desiredGeneration = null;
      _debounceTimer?.cancel();
      _debounceTimer = null;
      return;
    }
    _desired = next;
    _desiredGeneration = generation;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounce, () {
      _debounceTimer = null;
      unawaited(_drain());
    });
  }

  void _onInitSettled(int? generation) {
    _settledGeneration = generation;
    if (generation == null || _de1.connectedDe1OrNull is! BengleInterface) {
      if (_pushing) _restartAfterDrain = true;
      return;
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _desired = _currentTargetYield();
    _desiredGeneration = generation;
    if (_pushing) _restartAfterDrain = true;
    unawaited(_drain());
  }

  void _onProfileWaitEnd(void _) {
    if (!_heldWithProfile) return;
    _heldWithProfile = false;
    unawaited(_drain());
  }

  bool _isCurrent(De1Interface machine, int generation) =>
      identical(machine, _de1.connectedDe1OrNull) &&
      generation == _de1.connectionGeneration;

  Future<void> _drain() async {
    if (_pushing || _disposed) return;
    _pushing = true;
    try {
      while (!_disposed) {
        final grams = _desired;
        if (grams == null ||
            (grams == _lastPushed &&
                _desiredGeneration == _lastPushedGeneration)) {
          _desired = null;
          _desiredGeneration = null;
          return;
        }
        final machine = _de1.connectedDe1OrNull;
        if (machine is! BengleInterface) {
          _log.fine('SAW write skipped — connected machine is not Bengle');
          return;
        }
        if (_settledGeneration != _de1.connectionGeneration) return;
        if (_workflowDeviceSync?.profileWaits ?? false) {
          _heldWithProfile = true;
          _log.info(
            'SAW write held; its profile waits for the end of the shot',
          );
          return;
        }
        final generation = _de1.connectionGeneration;
        _inFlight = grams;
        try {
          await _de1.runDeviceWrite((device) async {
            if (identical(device, machine)) {
              await machine.setStopAtWeightTarget(grams);
            }
          });
          if (_disposed) return;
          if (!_isCurrent(machine, generation)) continue;
          _lastPushed = grams;
          _lastPushedGeneration = generation;
          if (_desired == grams && _desiredGeneration == generation) {
            _desired = null;
            _desiredGeneration = null;
          }
          _log.info('SAW target written: ${grams}g');
        } on De1WriteQueueFullException catch (e, st) {
          _log.warning('SAW write queue full', e, st);
          if (_isCurrent(machine, generation) &&
              _desired == grams &&
              _desiredGeneration == generation) {
            _scheduleRetry(grams, generation);
          }
          return;
        } on DeviceNotConnectedException {
          _log.fine('SAW write aborted — machine disconnected mid-call');
          if (!_isCurrent(machine, generation) ||
              _desired != grams ||
              _desiredGeneration != generation) {
            continue;
          }
          return;
        } catch (e, st) {
          _log.warning('SAW write failed', e, st);
          if (!_isCurrent(machine, generation) ||
              _desired != grams ||
              _desiredGeneration != generation) {
            continue;
          }
          return;
        } finally {
          _inFlight = null;
        }
      }
    } finally {
      final restart = _restartAfterDrain;
      _restartAfterDrain = false;
      _pushing = false;
      if (!_disposed &&
          restart &&
          _desired != null &&
          _de1.connectedDe1OrNull is BengleInterface) {
        unawaited(_drain());
      }
    }
  }

  void _scheduleRetry(double grams, int generation) {
    if (_retryTimer != null) return;
    _retryTimer = Timer(debounce, () {
      _retryTimer = null;
      if (!_disposed &&
          _desired == grams &&
          _desiredGeneration == generation &&
          _de1.connectedDe1OrNull is BengleInterface) {
        unawaited(_drain());
      }
    });
  }

  Future<void> dispose() async {
    _disposed = true;
    _workflow.removeListener(_onWorkflowChange);
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _desired = null;
    _desiredGeneration = null;
    _restartAfterDrain = false;
    await _profileWaitSub?.cancel();
    _profileWaitSub = null;
    await _initSettledSub?.cancel();
    _initSettledSub = null;
  }
}
