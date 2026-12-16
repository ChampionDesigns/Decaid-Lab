import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/device/impl/mock_de1/mock_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';

import 'mock_de1_fake_time.dart';

Profile _flowProfile({StepLimiter? limiter}) {
  return Profile(
    version: '1.0',
    title: 'flow-test',
    notes: '',
    author: 'test',
    beverageType: BeverageType.espresso,
    targetVolumeCountStart: 0,
    tankTemperature: 94.0,
    steps: [
      ProfileStepFlow(
        name: 'pour',
        flow: 3.0,
        limiter: limiter,
        seconds: 5,
        temperature: 94,
        sensor: TemperatureSensor.coffee,
        transition: TransitionType.fast,
        volume: 0,
      ),
    ],
  );
}

Profile _pressureProfile({StepLimiter? limiter}) {
  return Profile(
    version: '1.0',
    title: 'pressure-test',
    notes: '',
    author: 'test',
    beverageType: BeverageType.espresso,
    targetVolumeCountStart: 0,
    tankTemperature: 94.0,
    steps: [
      ProfileStepPressure(
        name: 'pour',
        pressure: 6.0,
        limiter: limiter,
        seconds: 5,
        temperature: 94,
        sensor: TemperatureSensor.coffee,
        transition: TransitionType.fast,
        volume: 0,
      ),
    ],
  );
}

void main() {
  group('MockDe1 flow→pressure coupling', () {
    MockDe1 newMachine() =>
        MockDe1(simulationTickInterval: const Duration(milliseconds: 10));

    mockDe1Test(
      'flow-step: reported flow approaches target over time',
      newMachine,
      (machine) async {
        await machine.setProfile(_flowProfile());
        await machine.requestState(MachineState.espresso);

        await Future.delayed(const Duration(milliseconds: 60));
        final snapshots = await machine.currentSnapshot
            .take(10)
            .toList()
            .withinSimulated(const Duration(seconds: 3));

        final firstFlow = snapshots.first.flow;
        final lastFlow = snapshots.last.flow;

        expect(
          lastFlow,
          greaterThan(firstFlow),
          reason: 'Flow should increase toward target',
        );
        expect(
          lastFlow,
          lessThanOrEqualTo(3.0),
          reason: 'Flow should not exceed target',
        );
      },
    );

    mockDe1Test(
      'flow-step: pressure builds as flow increases (coupling)',
      newMachine,
      (machine) async {
        await machine.setProfile(_flowProfile());
        await machine.requestState(MachineState.espresso);

        await Future.delayed(const Duration(milliseconds: 60));
        final snapshots = await machine.currentSnapshot
            .take(20)
            .toList()
            .withinSimulated(const Duration(seconds: 4));

        final pressures = snapshots.map((s) => s.pressure).toList();
        final flows = snapshots.map((s) => s.flow).toList();

        expect(
          pressures.last,
          greaterThan(pressures.first),
          reason: 'Pressure should build as flow pushes against puck',
        );
        expect(
          flows.last,
          greaterThan(flows.first),
          reason: 'Flow should rise toward target',
        );
      },
    );

    mockDe1Test('pressure-step: does not exceed pressure target', newMachine, (
      machine,
    ) async {
      await machine.setProfile(_pressureProfile());
      await machine.requestState(MachineState.espresso);

      await Future.delayed(const Duration(milliseconds: 60));
      final snapshots = await machine.currentSnapshot
          .take(30)
          .toList()
          .withinSimulated(const Duration(seconds: 5));

      for (final s in snapshots) {
        expect(
          s.pressure,
          lessThanOrEqualTo(6.5),
          reason: 'Pressure should not significantly exceed step target of 6.0',
        );
      }
    });

    mockDe1Test(
      'pressure-step: targetPressure reflects step target',
      newMachine,
      (machine) async {
        await machine.setProfile(_pressureProfile());
        await machine.requestState(MachineState.espresso);

        await Future.delayed(const Duration(milliseconds: 60));
        final snapshot = await machine.currentSnapshot.first.withinSimulated(
          const Duration(seconds: 2),
        );

        expect(snapshot.targetPressure, closeTo(6.0, 0.1));
      },
    );

    mockDe1Test('flow-step: targetFlow reflects step target', newMachine, (
      machine,
    ) async {
      await machine.setProfile(_flowProfile());
      await machine.requestState(MachineState.espresso);

      await Future.delayed(const Duration(milliseconds: 60));
      final snapshot = await machine.currentSnapshot.first.withinSimulated(
        const Duration(seconds: 2),
      );

      expect(snapshot.targetFlow, closeTo(3.0, 0.1));
    });

    mockDe1Test('pressure-step: flow limiter applies its range', newMachine, (
      machine,
    ) async {
      await machine.setProfile(
        _pressureProfile(limiter: const StepLimiter(value: 1.5, range: 5)),
      );
      await machine.requestState(MachineState.espresso);

      await Future.delayed(const Duration(milliseconds: 60));
      final snapshots = await machine.currentSnapshot
          .take(10)
          .toList()
          .withinSimulated(const Duration(seconds: 3));

      expect(
        snapshots.map((snapshot) => snapshot.flow),
        everyElement(lessThanOrEqualTo(6.5)),
      );
      expect(snapshots.any((snapshot) => snapshot.flow > 1.5), isTrue);
    });

    mockDe1Test('flow-step: pressure limiter applies its range', newMachine, (
      machine,
    ) async {
      await machine.setProfile(
        _flowProfile(limiter: const StepLimiter(value: 0.15, range: 1)),
      );
      await machine.requestState(MachineState.espresso);

      await Future.delayed(const Duration(milliseconds: 60));
      final snapshots = await machine.currentSnapshot
          .take(10)
          .toList()
          .withinSimulated(const Duration(seconds: 3));

      expect(
        snapshots.map((snapshot) => snapshot.pressure),
        everyElement(lessThanOrEqualTo(1.15)),
      );
      expect(snapshots.any((snapshot) => snapshot.pressure > 0.15), isTrue);
    });

    mockDe1Test('wider limiter range produces a softer response', newMachine, (
      machine,
    ) async {
      Future<double> lastFlow(double range) async {
        final rangedMachine = MockDe1(
          simulationTickInterval: const Duration(milliseconds: 10),
        );
        await rangedMachine.onConnect();
        try {
          await rangedMachine.setProfile(
            _pressureProfile(limiter: StepLimiter(value: 1.5, range: range)),
          );
          await rangedMachine.requestState(MachineState.espresso);
          await Future.delayed(const Duration(milliseconds: 60));
          final snapshots = await rangedMachine.currentSnapshot
              .take(10)
              .toList()
              .withinSimulated(const Duration(seconds: 3));
          return snapshots.last.flow;
        } finally {
          await rangedMachine.onDisconnect();
        }
      }

      final narrowRangeFlow = await lastFlow(0.1);
      final wideRangeFlow = await lastFlow(5);

      expect(wideRangeFlow, greaterThan(narrowRangeFlow));
    });
  });
}
