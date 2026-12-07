part of 'unified_de1.dart';

mixin ScaleCalibrationCapability on UnifiedDe1 {
  static const double _minCalibrationWeightGrams = 1.0;
  static const double _maxCalibrationWeightGrams = 10000.0;
  static const Duration scaleCalibrationStartWait = Duration(
    milliseconds: 1500,
  );
  static const Duration scaleCalibrationPollInterval = Duration(
    milliseconds: 100,
  );

  Future<void> _calCommandQueue = Future<void>.value();

  Future<ScaleCalibrationState> getScaleCalibrationState() async {
    final raw = await readMmrInt(BengleMmr.scaleCalState);
    return ScaleCalibrationState.decode(raw);
  }

  Future<ScaleCalibrationStartResult> startScaleCalibration(
    ScaleCalibrationCommand command, {
    double? weightGrams,
  }) {
    final run = _calCommandQueue.then(
      (_) => _startScaleCalibration(command, weightGrams: weightGrams),
    );
    _calCommandQueue = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<ScaleCalibrationStartResult> _startScaleCalibration(
    ScaleCalibrationCommand command, {
    double? weightGrams,
  }) async {
    if (command != ScaleCalibrationCommand.abort &&
        latestMachineState != MachineState.idle) {
      return ScaleCalibrationStartResult.notReady;
    }
    if (command == ScaleCalibrationCommand.latch) {
      final weight = (weightGrams ?? 200.0).clamp(
        _minCalibrationWeightGrams,
        _maxCalibrationWeightGrams,
      );
      await writeMmrScaled(BengleMmr.scaleCalWeight, weight);
    }
    final before = await getScaleCalibrationState();
    await writeMmrInt(BengleMmr.scaleCalCmd, command.wireValue);
    final started = command == ScaleCalibrationCommand.abort
        ? (ScaleCalibrationState s) => s.step == ScaleCalibrationStep.idle
        : (ScaleCalibrationState s) => s.step != before.step;
    return await _awaitScaleCalibrationStep(started)
        ? ScaleCalibrationStartResult.accepted
        : ScaleCalibrationStartResult.notStarted;
  }

  Future<bool> _awaitScaleCalibrationStep(
    bool Function(ScaleCalibrationState) reached,
  ) async {
    final elapsed = Stopwatch()..start();
    while (true) {
      if (reached(await getScaleCalibrationState())) return true;
      if (elapsed.elapsed >= scaleCalibrationStartWait) return false;
      await Future<void>.delayed(scaleCalibrationPollInterval);
    }
  }
}
