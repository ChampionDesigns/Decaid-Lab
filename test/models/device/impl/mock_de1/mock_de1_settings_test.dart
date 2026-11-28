import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/de1_interface.dart';
import 'package:reaprime/src/models/device/impl/mock_de1/mock_de1.dart';

void main() {
  late MockDe1 de1;

  setUp(() {
    de1 = MockDe1();
  });

  test('keeps a written flush temperature', () async {
    await de1.setFlushTemperature(88.5);
    expect(await de1.getFlushTemperature(), 88.5);
  });

  test('keeps a written flush timeout', () async {
    await de1.setFlushTimeout(7.0);
    expect(await de1.getFlushTimeout(), 7.0);
  });

  test('flush defaults stay at the previous simulated values', () async {
    expect(await de1.getFlushTemperature(), 25.0);
    expect(await de1.getFlushTimeout(), 10.0);
  });

  test('machine settings report the written flush values', () async {
    await de1.setFlushTemperature(91.0);
    await de1.setFlushTimeout(4.0);
    final settings = await de1.getMachineSettingsSnapshot();
    expect(settings.flushTemperature, 91.0);
    expect(settings.flushTimeout, 4.0);
  });

  test('keeps every other written setting', () async {
    await de1.setUsbChargerMode(true);
    await de1.setFlowEstimation(1.2);
    await de1.setSteamPurgeMode(1);
    await de1.setFanThreshhold(41);
    await de1.setSteamFlow(1.7);
    await de1.setHotWaterFlow(6.5);
    await de1.setFlushFlow(5.5);
    await de1.setTankTempThreshold(33);
    await de1.setHeaterIdleTemp(96.0);
    await de1.setHeaterPhase1Flow(2.0);
    await de1.setHeaterPhase2Flow(4.0);
    await de1.setHeaterPhase2Timeout(6.0);
    await de1.setHeaterVoltage(De1HeaterVoltage.v220);
    await de1.setRefillKitSettings(De1RefillKitSettings.forceOff);

    expect(await de1.getUsbChargerMode(), isTrue);
    expect(await de1.getFlowEstimation(), 1.2);
    expect(de1.cachedFlowEstimation, 1.2);
    expect(await de1.getSteamPurgeMode(), 1);
    expect(await de1.getFanThreshhold(), 41);
    expect(await de1.getSteamFlow(), 1.7);
    expect(await de1.getHotWaterFlow(), 6.5);
    expect(await de1.getFlushFlow(), 5.5);
    expect(await de1.getTankTempThreshold(), 33);
    expect(await de1.getHeaterIdleTemp(), 96.0);
    expect(await de1.getHeaterPhase1Flow(), 2.0);
    expect(await de1.getHeaterPhase2Flow(), 4.0);
    expect(await de1.getHeaterPhase2Timeout(), 6.0);
    expect(await de1.getHeaterVoltage(), De1HeaterVoltage.v220);
    expect(await de1.getRefillKitSettings(), De1RefillKitSettings.forceOff);
  });

  test('keeps written shot settings', () async {
    final written = De1ShotSettings(
      steamSetting: 1,
      targetSteamTemp: 140,
      targetSteamDuration: 45,
      targetHotWaterTemp: 80,
      targetHotWaterVolume: 120,
      targetHotWaterDuration: 30,
      targetShotVolume: 40,
      groupTemp: 92,
    );
    await de1.updateShotSettings(written);
    final read = await de1.shotSettings.first;
    expect(read.targetSteamTemp, 140);
    expect(read.targetHotWaterVolume, 120);
    expect(read.groupTemp, 92);
  });

  test('keeps a written flow calibration', () async {
    await de1.writeCalibration(
      const De1Calibration(
        target: De1CalibrationTarget.flow,
        de1ReportedValue: 1.0,
        measuredValue: 1.1,
      ),
    );
    final read = await de1.readCalibration(De1CalibrationTarget.flow);
    expect(read.measuredValue, closeTo(1.1, 1e-9));
  });

  test('keeps a written refill level', () async {
    await de1.setRefillLevel(12);
    final levels = await de1.waterLevels.first;
    expect(levels.refillLevel, 12.0);
  });
}
