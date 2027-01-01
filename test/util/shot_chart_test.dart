import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/scale_controller.dart';
import 'package:reaprime/src/models/data/shot_snapshot.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/util/shot_chart.dart';

const _samples = 20;
const _machineLines = 9;
final _start = DateTime(2027);

ShotSnapshot _snapshot(int index, {required bool hasScale}) {
  final timestamp = _start.add(Duration(milliseconds: 100 * index));
  return ShotSnapshot(
    machine: MachineSnapshot(
      timestamp: timestamp,
      state: const MachineStateSnapshot(
        state: MachineState.espresso,
        substate: MachineSubstate.pouring,
      ),
      flow: 2,
      pressure: 9,
      targetFlow: 2,
      targetPressure: 9,
      mixTemperature: 90,
      groupTemperature: 90,
      targetMixTemperature: 90,
      targetGroupTemperature: 90,
      profileFrame: 1,
      steamTemperature: 140,
    ),
    scale: hasScale
        ? WeightSnapshot(
            timestamp: timestamp,
            weight: index.toDouble(),
            weightFlow: 1,
          )
        : null,
  );
}

void main() {
  for (final (label, samplesWithScale) in [
    ('a scale in each sample', _samples),
    ('a scale only in the first samples', 10),
    ('no scale', 0),
  ]) {
    testWidgets('draws a shot with $label', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ShotChart(
              shotSnapshots: [
                for (var i = 0; i < _samples; i++)
                  _snapshot(i, hasScale: i < samplesWithScale),
              ],
              shotStartTime: _start,
            ),
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      final data = tester.widget<LineChart>(find.byType(LineChart)).data;
      final machineLines = data.lineBarsData.take(_machineLines);
      final scaleLines = data.lineBarsData.skip(_machineLines).toList();
      expect(
        machineLines.map((line) => line.spots.length),
        everyElement(_samples),
      );
      if (samplesWithScale == 0) {
        expect(scaleLines, isEmpty);
        return;
      }
      final [weight, weightFlow] = scaleLines;
      expect(weight.spots, [
        for (var i = 0; i < samplesWithScale; i++) FlSpot(i * 100, i / 10),
      ]);
      expect(weightFlow.spots, [
        for (var i = 0; i < samplesWithScale; i++) FlSpot(i * 100, 1),
      ]);
      final labels = data.lineTouchData.touchTooltipData.getTooltipItems([
        LineBarSpot(weight, _machineLines, weight.spots.last),
        LineBarSpot(weightFlow, _machineLines + 1, weightFlow.spots.last),
      ]);
      expect(labels.map((item) => item!.text), [
        startsWith('Weight: '),
        startsWith('Weight flow: '),
      ]);
    });
  }
}
