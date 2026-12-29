import 'package:reaprime/src/models/device/guided_descale.dart';
import 'package:reaprime/src/models/device/machine.dart';

enum _Activity { pump, timedPause, openPause }

class _Segment {
  const _Segment(this.activity, this.ticks);

  final _Activity activity;
  final int ticks;
}

class MockGuidedDescale {
  static const int _ticksPerPauseUnit = 50;
  static const int _secondsPerPauseUnit = 5;
  static const _shortPump = _Segment(_Activity.pump, 5);
  static const _pump = _Segment(_Activity.pump, 20);
  static const _timedPause = _Segment(
    _Activity.timedPause,
    2 * _ticksPerPauseUnit,
  );
  static const _openPause = _Segment(_Activity.openPause, 20);
  static const List<_Segment> _coolDown = [_pump, _timedPause, _pump];
  static const List<_Segment> _rinse = [_openPause, _pump, _timedPause, _pump];
  static const int _restriction = 1080;
  static const double _flow = 8;
  static const Map<int, int> _actionForPrompt = {
    1: 1,
    2: 2,
    4: 1,
    5: 1,
    6: 1,
    8: 1,
  };
  static const int _ticksPerTankCheck = 20;
  static const int _tankSettling = 4;
  static const Map<int, List<int>> _tankChecks = {
    2: [2, 3, _tankSettling, 1],
    4: [2, 3, _tankSettling, 6],
    5: [2, 3, _tankSettling, 1],
    8: [3, _tankSettling, 1],
  };
  static const int _causeNoTank = 4;
  static const int _causeLowLevel = 5;

  MachineState _state = MachineState.idle;
  int _step = 0;
  int _prompt = 0;
  int _promptNumber = 0;
  int _lastPromptNumber = 0;
  int _blockedPrompt = 0;
  int _tankTick = 0;
  int _cause = 0;
  List<_Segment> _segments = const [];
  int _tick = 0;
  int _passes = 0;
  int _sessionCount = 0;
  bool _acidFlag = false;
  bool _measured = false;
  bool _tankChecked = false;
  GuidedDescaleRecord _record = const GuidedDescaleRecord.none();

  bool get active => _step != 0 || _acidFlag;

  GuidedDescaleRecord get record => _record;

  MachineStateSnapshot get snapshot => MachineStateSnapshot(
    state: _state,
    substate: _state == MachineState.idle
        ? MachineSubstate.descalePending
        : _substates[_step - 1],
  );

  static const List<MachineSubstate> _substates = [
    MachineSubstate.descalePrecheck,
    MachineSubstate.descaleCool,
    MachineSubstate.descaleAcidIn,
    MachineSubstate.descaleAcidCharge,
    MachineSubstate.descaleAcidPass,
    MachineSubstate.descaleWaterIn,
    MachineSubstate.descaleRinse,
    MachineSubstate.descaleFinalWater,
    MachineSubstate.descaleDone,
  ];

  GuidedDescaleStatus get status => GuidedDescaleStatus(
    step: _step,
    prompt: _prompt,
    promptNumber: _promptNumber,
    passes: _passes,
    acidFlag: _acidFlag,
    exposure: 0,
    heatersLocked: active,
    recommendedLevel: 0,
    cause: _cause,
    minutesLeft: _acidFlag && _step >= 3 && _step <= 5 ? 180 : null,
    progress: _stepTicks > 0 ? 100 * _tick ~/ _stepTicks : null,
    flowReference: null,
    flowFirst: _measured ? _restriction : null,
    flowLast: _measured ? _restriction : null,
    lastFlow: _measured ? _flow : null,
    plannedPause: _activity != null && _activity != _Activity.pump,
    plannedPauseSeconds: _activity == _Activity.timedPause
        ? (_segmentTicksLeft / _ticksPerPauseUnit).ceil() * _secondsPerPauseUnit
        : null,
    tankCheck: _tankCheck,
  );

  int? get _tankCheck {
    final checks = _tankChecks[_prompt];
    if (checks == null) return null;
    final index = _tankTick ~/ _ticksPerTankCheck;
    return index < checks.length ? checks[index] : checks.last;
  }

  bool get _tankReady {
    final checks = _tankChecks[_prompt];
    return checks == null || _tankCheck == checks.last;
  }

  int get _tankCause =>
      _tankCheck == _tankSettling ? _causeLowLevel : _causeNoTank;

  int get _stepTicks =>
      _segments.fold(0, (total, segment) => total + segment.ticks);

  (_Activity?, int) get _position {
    var end = 0;
    for (final segment in _segments) {
      end += segment.ticks;
      if (_tick < end) return (segment.activity, end - _tick);
    }
    return (null, 0);
  }

  _Activity? get _activity => _position.$1;

  int get _segmentTicksLeft => _position.$2;

  void start(GuidedDescalePhase phase) {
    switch (phase) {
      case GuidedDescalePhase.cooldown:
        if (active) return;
        _measured = false;
        _tankChecked = false;
        _passes = 0;
        _state = MachineState.cooldown;
        _openPrompt(step: 1, prompt: 1);
      case GuidedDescalePhase.acid:
        if (_state != MachineState.idle || _step != 2) return;
        _state = MachineState.descaling;
        _acidFlag = true;
        _openPrompt(step: 3, prompt: 2);
      case GuidedDescalePhase.rinse:
        if (!_acidFlag || _state != MachineState.idle) return;
        _startRinse();
    }
  }

  void command({required int action, required int promptNumber}) {
    if (_prompt == 0) return;
    if (action == 8) {
      if (promptNumber == 0) _promptNumber = _nextPromptNumber();
      return;
    }
    if (promptNumber != _promptNumber) return;
    if (action == 9) {
      _openRinseFailed();
      return;
    }
    if (_actionForPrompt[_prompt] != action) return;
    if (!_tankReady) {
      _cause = _tankCause;
      return;
    }
    if (_prompt == 6) {
      _switchPrompt(_blockedPrompt, cause: 0);
      return;
    }
    if (_prompt == 8) {
      _runStep(_step, _rinse);
      return;
    }
    if (_step == 3) _passes = 1;
    _runStep(_step + 1, _step == 1 ? _coolDown : const [_shortPump]);
  }

  void requestIdle() {
    if (!_acidFlag) {
      _end();
    } else if (_state == MachineState.descaling) {
      _startRinse();
    }
  }

  void tick() {
    if (_step == 0 && _acidFlag) {
      _finish();
      return;
    }
    if (_tankChecks.containsKey(_prompt)) _tankTick++;
    if (_segments.isEmpty || ++_tick < _stepTicks) return;
    _stopRun();
    switch (_step) {
      case 2:
        _state = MachineState.idle;
      case 5:
        _measured = true;
        _startRinse();
      case 7 when !_tankChecked:
        _tankChecked = true;
        _openPrompt(step: 7, prompt: 8);
      case 7:
        _openPrompt(step: 8, prompt: 5);
      case 9:
        _end();
      default:
        _runStep(_step + 1, const [_shortPump]);
    }
  }

  void _startRinse() {
    _state = MachineState.waterPathRinse;
    _openPrompt(step: 6, prompt: 4);
  }

  void _openRinseFailed() {
    if ((_prompt != 4 && _prompt != 5) || _tankReady) return;
    _blockedPrompt = _prompt;
    _switchPrompt(6, cause: _tankCause);
  }

  void _switchPrompt(int prompt, {required int cause}) {
    _prompt = prompt;
    _promptNumber = _nextPromptNumber();
    _cause = cause;
  }

  void _openPrompt({required int step, required int prompt}) {
    _step = step;
    _stopRun();
    _prompt = prompt;
    _tankTick = 0;
    _cause = 0;
    _promptNumber = _nextPromptNumber();
  }

  int _nextPromptNumber() => _lastPromptNumber = _lastPromptNumber % 255 + 1;

  void _runStep(int step, List<_Segment> segments) {
    _step = step;
    _cause = 0;
    _prompt = 0;
    _promptNumber = 0;
    _segments = segments;
    _tick = 0;
  }

  void _stopRun() {
    _segments = const [];
    _tick = 0;
  }

  void _end() {
    _step = 0;
    _prompt = 0;
    _promptNumber = 0;
    _stopRun();
    _state = MachineState.idle;
  }

  void _finish() {
    _acidFlag = false;
    _sessionCount = (_sessionCount + 1) % 256;
    const volumes = GuidedDescaleVolumes(
      steam: 600,
      group: 40,
      spigot: 20,
      returnPath: 300,
    );
    _record = GuidedDescaleRecord(
      result: 1,
      passes: _passes,
      step: 9,
      cause: 0,
      exposure: 0,
      acidMinutes: 24,
      acidVolume: volumes,
      rinseVolume: volumes,
      restrictionBefore: _measured ? _restriction : null,
      restrictionAfter: 1050,
      flowBefore: _measured ? _flow : null,
      flowAfter: _flow,
      message: _measured ? 1 : 0,
      sessionCount: _sessionCount,
    );
  }
}
