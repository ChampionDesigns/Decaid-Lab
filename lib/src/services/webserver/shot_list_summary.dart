import 'package:reaprime/src/models/data/shot_record.dart';
import 'package:reaprime/src/models/device/machine.dart';

const double _minimumPourFlowMlPerSecond = 0.2;

const _shotSubstates = {MachineSubstate.preinfusion, MachineSubstate.pouring};

Map<String, double?> shotListSummary(ShotRecord shot) {
  final shotSamples = shot.measurements
      .map((sample) => sample.machine)
      .where(_isShotSample)
      .toList(growable: false);
  if (shotSamples.isEmpty) {
    return const {
      'durationSeconds': null,
      'peakPressureBar': null,
      'averageFlowMlPerSecond': null,
    };
  }
  return {
    'durationSeconds': _durationSeconds(shotSamples),
    'peakPressureBar': _peakPressure(shotSamples),
    'averageFlowMlPerSecond': _averagePourFlow(shotSamples),
  };
}

Map<String, dynamic> shotListItemJson(ShotRecord shot) => {
  ...shot.toJsonWithoutMeasurements(),
  ...shotListSummary(shot),
};

bool _isShotSample(MachineSnapshot machine) =>
    machine.state.state == MachineState.espresso &&
    _shotSubstates.contains(machine.state.substate);

double _durationSeconds(List<MachineSnapshot> samples) {
  final times = samples.map((s) => s.timestamp);
  final earliest = times.reduce((a, b) => a.isBefore(b) ? a : b);
  final latest = times.reduce((a, b) => a.isAfter(b) ? a : b);
  return latest.difference(earliest).inMicroseconds /
      Duration.microsecondsPerSecond;
}

double? _peakPressure(List<MachineSnapshot> samples) {
  double? peak;
  for (final sample in samples) {
    final pressure = sample.pressure;
    if (!pressure.isFinite) continue;
    if (peak == null || pressure > peak) peak = pressure;
  }
  return peak;
}

double? _averagePourFlow(List<MachineSnapshot> samples) {
  var mean = 0.0;
  var count = 0;
  for (final sample in samples) {
    final flow = sample.flow;
    if (!flow.isFinite || flow < _minimumPourFlowMlPerSecond) continue;
    count += 1;
    mean += (flow - mean) / count;
  }
  return count == 0 || !mean.isFinite ? null : mean;
}
