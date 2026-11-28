import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/device/bengle_interface.dart';
import 'package:reaprime/src/models/device/de1_interface.dart';
import 'package:reaprime/src/models/device/impl/bengle/mock_bengle.dart';
import 'package:reaprime/src/models/device/impl/mock_de1/mock_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';

void main() {
  group('MockBengle', () {
    test('implements BengleInterface', () {
      final m = MockBengle();
      expect(m, isA<BengleInterface>());
    });

    test(
      'still implements De1Interface (so existing scan paths consume it)',
      () {
        final m = MockBengle();
        expect(m, isA<De1Interface>());
      },
    );

    test('extends MockDe1 to reuse the simulated state machine', () {
      final m = MockBengle();
      expect(m, isA<MockDe1>());
    });

    test('default deviceId is "MockBengle"', () {
      final m = MockBengle();
      expect(m.deviceId, equals('MockBengle'));
    });

    test('default name is "MockBengle" (matches MockDe1 convention)', () {
      final m = MockBengle();
      expect(m.name, equals('MockBengle'));
    });

    test('deviceId can be overridden via constructor', () {
      final m = MockBengle(deviceId: 'CustomBengleId');
      expect(m.deviceId, equals('CustomBengleId'));
    });
  });

  group('MockBengle SAW', () {
    test('initial target is 0.0 (off)', () async {
      final m = MockBengle();
      expect(await m.getStopAtWeightTarget(), 0.0);
    });

    test('setStopAtWeightTarget stores the value', () async {
      final m = MockBengle();
      await m.setStopAtWeightTarget(30.0);
      expect(await m.getStopAtWeightTarget(), 30.0);
    });

    test('clamps over-range values to 10000.0', () async {
      final m = MockBengle();
      await m.setStopAtWeightTarget(12000.0);
      expect(await m.getStopAtWeightTarget(), 10000.0);
    });

    test('clamps negative values to 0.0', () async {
      final m = MockBengle();
      await m.setStopAtWeightTarget(-10.0);
      expect(await m.getStopAtWeightTarget(), 0.0);
    });

    test('stopAtWeightTarget stream emits cached value', () async {
      final m = MockBengle();
      await m.setStopAtWeightTarget(36.0);
      expect(await m.stopAtWeightTarget.first, 36.0);
    });
  });

  group('MockBengle cup warmer', () {
    test('initial setpoint is 0.0 (off)', () async {
      final m = MockBengle();
      expect(await m.getCupWarmerTemperature(), 0.0);
    });

    test('setCupWarmerTemperature stores the value', () async {
      final m = MockBengle();
      await m.setCupWarmerTemperature(60.0);
      expect(await m.getCupWarmerTemperature(), 60.0);
    });

    test('clamps over-range values to 80.0', () async {
      final m = MockBengle();
      await m.setCupWarmerTemperature(120.0);
      expect(await m.getCupWarmerTemperature(), 80.0);
    });

    test('clamps negative values to 0.0', () async {
      final m = MockBengle();
      await m.setCupWarmerTemperature(-10.0);
      expect(await m.getCupWarmerTemperature(), 0.0);
    });
  });

  group('MockBengle values that the skin writes and reads', () {
    test(
      'keeps a written refill level and reports it on waterLevels',
      () async {
        final m = MockBengle();
        await m.setRefillLevel(17);
        final levels = await m.waterLevels.first;
        expect(levels.refillLevel, 17.0);
      },
    );

    test('keeps a written tank temperature threshold', () async {
      final m = MockBengle();
      await m.setTankTempThreshold(42);
      expect(await m.getTankTempThreshold(), 42);
      final settings = await m.getMachineSettingsSnapshot();
      expect(settings.tankTempThreshold, 42);
    });

    test('a sent profile sets the tank temperature threshold', () async {
      final m = MockBengle();
      await m.setTankTempThreshold(37);
      await m.setProfile(_profileWithTankTemperature(12.6));
      expect(await m.getTankTempThreshold(), 13);
      final settings = await m.getMachineSettingsSnapshot();
      expect(settings.tankTempThreshold, 13);
    });

    test(
      'heater voltage setting and measured voltage share one seed',
      () async {
        final m = MockBengle();
        final setting = await m.getHeaterVoltage();
        expect(setting, isNot(De1HeaterVoltage.unset));
        expect(m.machineInfo.extra['voltage'], setting.voltage);
        expect(
          De1HeaterVoltage.fromInt(m.machineInfo.extra['voltage'] as int),
          setting,
        );
      },
    );

    test('a chosen mains supply seeds both voltage values', () async {
      final m = MockBengle(mainsVoltage: De1HeaterVoltage.v110);
      expect(await m.getHeaterVoltage(), De1HeaterVoltage.v110);
      expect(m.machineInfo.extra['voltage'], 120);
    });

    test(
      'a changed voltage setting does not change the measured mains',
      () async {
        final m = MockBengle();
        final measured = m.machineInfo.extra['voltage'];
        await m.setHeaterVoltage(De1HeaterVoltage.v110);
        expect(await m.getHeaterVoltage(), De1HeaterVoltage.v110);
        expect(m.machineInfo.extra['voltage'], measured);
      },
    );

    test('idle temperatures start steady at the idle target', () async {
      final m = MockBengle(
        simulationTickInterval: const Duration(milliseconds: 10),
      );
      final samples = <MachineSnapshot>[];
      final sub = m.currentSnapshot.listen(samples.add);
      await m.onConnect();
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      await sub.cancel();
      await m.onDisconnect();

      expect(samples.length, greaterThanOrEqualTo(2));
      for (final s in samples) {
        expect(s.state.state, MachineState.idle);
        expect(s.mixTemperature, s.targetMixTemperature);
        expect(s.groupTemperature, s.targetGroupTemperature);
        expect(s.groupTemperature, greaterThan(80));
        expect(s.steamTemperature, 150);
      }
    });
  });
}

Profile _profileWithTankTemperature(double tankTemperature) => Profile(
  version: '2',
  title: 'Tank',
  notes: '',
  author: 'test',
  beverageType: BeverageType.espresso,
  targetVolumeCountStart: 0,
  tankTemperature: tankTemperature,
  steps: [
    ProfileStepPressure(
      name: 'pour',
      transition: TransitionType.fast,
      volume: 0,
      seconds: 30,
      temperature: 93,
      sensor: TemperatureSensor.coffee,
      pressure: 9,
    ),
  ],
);
