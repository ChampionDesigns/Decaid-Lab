import 'package:reaprime/src/models/data/step_shaper.dart';

abstract interface class StepShaperReporter {
  StepShaperReport? get lastStepShaperReport;
}

StepShaperReport? stepShaperReportedBy(Object? machine) =>
    machine is StepShaperReporter ? machine.lastStepShaperReport : null;
