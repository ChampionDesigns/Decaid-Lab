import 'package:reaprime/src/models/device/guided_descale.dart';
import 'package:reaprime/src/models/device/machine.dart';

class MockGuidedDescale {
  static const int ticksPerStep = 5;
  static const int _restriction = 1080;
  static const double _flow = 8;
  static const Map<int, int> _actionForPrompt = {1: 1, 2: 2, 4: 1, 5: 1};

  MachineState _state = MachineState.idle;
  int _step = 0;
  int _prompt = 0;
  int _promptNumber = 0;
  int _lastPromptNumber = 0;
  int _ticksLeft = 0;
  int _passes = 0;
  int _sessionCount = 0;
  bool _acidFlag = false;
  bool _checked = false;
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
    mode: _checked ? 1 : 0,
    passes: _passes,
    acidFlag: _acidFlag,
    exposure: 0,
    heatersLocked: active,
    recommendedLevel: 0,
    cause: 0,
    minutesLeft: _acidFlag && _step >= 3 && _step <= 5 ? 180 : null,
    progress: _ticksLeft > 0
        ? 100 * (ticksPerStep - _ticksLeft) ~/ ticksPerStep
        : null,
    flowReference: null,
    flowFirst: _checked ? _restriction : null,
    flowLast: _checked ? _restriction : null,
    lastFlow: _checked ? _flow : null,
  );

  void start(GuidedDescalePhase phase) {
    switch (phase) {
      case GuidedDescalePhase.cooldown:
        if (active) return;
        _checked = false;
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
    if (promptNumber != _promptNumber || _actionForPrompt[_prompt] != action) {
      return;
    }
    if (_step == 3) _passes = 1;
    _runStep(_step + 1);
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
    if (_ticksLeft == 0 || --_ticksLeft > 0) return;
    switch (_step) {
      case 2:
        _checked = true;
        _state = MachineState.idle;
      case 5:
        _startRinse();
      case 7:
        _openPrompt(step: 8, prompt: 5);
      case 9:
        _end();
      default:
        _runStep(_step + 1);
    }
  }

  void _startRinse() {
    _state = MachineState.waterPathRinse;
    _openPrompt(step: 6, prompt: 4);
  }

  void _openPrompt({required int step, required int prompt}) {
    _step = step;
    _ticksLeft = 0;
    _prompt = prompt;
    _promptNumber = _nextPromptNumber();
  }

  int _nextPromptNumber() => _lastPromptNumber = _lastPromptNumber % 255 + 1;

  void _runStep(int step) {
    _step = step;
    _prompt = 0;
    _promptNumber = 0;
    _ticksLeft = ticksPerStep;
  }

  void _end() {
    _step = 0;
    _prompt = 0;
    _promptNumber = 0;
    _ticksLeft = 0;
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
      mode: 1,
      passes: _passes,
      step: 9,
      cause: 0,
      exposure: 0,
      acidMinutes: 24,
      acidVolume: volumes,
      rinseVolume: volumes,
      restrictionBefore: _restriction,
      restrictionAfter: 1050,
      flowBefore: _flow,
      flowAfter: _flow,
      message: 1,
      sessionCount: _sessionCount,
    );
  }
}
