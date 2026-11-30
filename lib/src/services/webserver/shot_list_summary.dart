import 'package:reaprime/src/models/data/shot_record.dart';
import 'package:reaprime/src/models/device/machine.dart';

Map<String, double?> shotListSummary(ShotRecord shot) {
  final samples = shot.measurements;
  if (samples.isEmpty) {
    return const {
      'durationSeconds': null,
      'peakPressureBar': null,
      'averageFlowMlPerSecond': null,
    };
  }
  return {
    'durationSeconds': _durationSeconds(shot),
    'peakPressureBar': _peakPressure(shot),
    'averageFlowMlPerSecond': _averagePourFlow(shot),
  };
}

Map<String, dynamic> shotListItemJson(ShotRecord shot) => {
  ...shot.toJsonWithoutMeasurements(),
  ...shotListSummary(shot),
};

double _durationSeconds(ShotRecord shot) {
  final first = shot.measurements.first.machine.timestamp;
  final last = shot.measurements.last.machine.timestamp;
  return last.difference(first).inMicroseconds / Duration.microsecondsPerSecond;
}

double? _peakPressure(ShotRecord shot) {
  double? peak;
  for (final sample in shot.measurements) {
    final pressure = sample.machine.pressure;
    if (!pressure.isFinite) continue;
    if (peak == null || pressure > peak) peak = pressure;
  }
  return peak;
}

double? _averagePourFlow(ShotRecord shot) {
  var sum = 0.0;
  var count = 0;
  for (final sample in shot.measurements) {
    final machine = sample.machine;
    if (machine.state.substate != MachineSubstate.pouring) continue;
    if (!machine.flow.isFinite) continue;
    sum += machine.flow;
    count += 1;
  }
  return count == 0 ? null : sum / count;
}
