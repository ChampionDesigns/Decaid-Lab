import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:reaprime/src/models/data/step_shaper.dart';

@immutable
class StepShaperDefaults extends Equatable {
  const StepShaperDefaults.unsupported() : settings = null;

  const StepShaperDefaults.available(StepShaper this.settings);

  final StepShaper? settings;

  bool get supported => settings != null;

  factory StepShaperDefaults.fromRow(List<int> row) {
    if (row.isEmpty || row[0] != StepShaper.version) {
      return const StepShaperDefaults.unsupported();
    }
    try {
      return StepShaperDefaults.available(StepShaper.fromBlockBytes(row));
    } on ArgumentError catch (e) {
      throw FormatException('CurveShaperDefaults row: ${e.message}');
    }
  }

  @override
  List<Object?> get props => [settings];
}

abstract interface class StepShaperDefaultsReader {
  Future<StepShaperDefaults> readStepShaperDefaults();
}
