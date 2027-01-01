import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/machine.dart';

MachineState mapDe1ToMachineState(De1StateEnum de1State) {
  switch (de1State) {
    case De1StateEnum.sleep:
    case De1StateEnum.goingToSleep:
      return MachineState.sleeping;

    case De1StateEnum.idle:
    case De1StateEnum.noRequest:
      return MachineState.idle;

    case De1StateEnum.schedIdle:
      return MachineState.schedIdle;

    case De1StateEnum.init:
    case De1StateEnum.inBootLoader:
      return MachineState.booting;

    case De1StateEnum.busy:
      return MachineState.busy;
    case De1StateEnum.longCal:
    case De1StateEnum.shortCal:
      return MachineState.calibration;
    case De1StateEnum.selfTest:
      return MachineState.selfTest;

    case De1StateEnum.espresso:
      return MachineState.espresso;

    case De1StateEnum.hotWater:
      return MachineState.hotWater;
    case De1StateEnum.hotWaterRinse:
      return MachineState.flush;

    case De1StateEnum.steam:
      return MachineState.steam;

    case De1StateEnum.steamRinse:
      return MachineState.steamRinse;

    case De1StateEnum.airPurge:
      return MachineState.airPurge;

    case De1StateEnum.clean:
    case De1StateEnum.cleanRinse:
      return MachineState.cleaning;

    case De1StateEnum.descale:
      return MachineState.descaling;

    case De1StateEnum.skipToNext:
      return MachineState.skipStep;

    case De1StateEnum.refill:
      return MachineState.needsWater;

    case De1StateEnum.fatalError:
      return MachineState.error;

    case De1StateEnum.fwUpgrade:
      return MachineState.fwUpgrade;
    case De1StateEnum.pistonPurge:
      return MachineState.pistonPurge;
    case De1StateEnum.cooldown:
      return MachineState.cooldown;
    case De1StateEnum.waterPathRinse:
      return MachineState.waterPathRinse;
    case De1StateEnum.unknown:
      return MachineState.error;
  }
}

const int _pumpPurgeNeededSubstateByte = 26;
const int _descalePendingSubstateByte = 27;
const int _errorTooHotForDescaleSubstateByte = 223;
const int _firstErrorSubstateByte = 200;

bool isGuidedDescaleState(De1StateEnum state) =>
    state == De1StateEnum.descale ||
    state == De1StateEnum.cooldown ||
    state == De1StateEnum.waterPathRinse;

MachineStateSnapshot mapDe1StateInfoToMachineStateSnapshot({
  required int stateByte,
  required int substateByte,
  required bool bengle,
  bool guidedDescale = false,
}) {
  final rawState = De1StateEnum.fromHexValue(stateByte);
  if (guidedDescale) {
    final substate = _mapGuidedDescaleSubstate(rawState, substateByte);
    if (substate != null) {
      return MachineStateSnapshot(
        state: mapDe1ToMachineState(rawState),
        substate: substate,
      );
    }
  }
  if (bengle && rawState == De1StateEnum.pistonPurge) {
    return MachineStateSnapshot(
      state: MachineState.pistonPurge,
      substate: mapDe1PistonPurgeStage(substateByte),
    );
  }
  if (bengle &&
      rawState == De1StateEnum.idle &&
      substateByte == _pumpPurgeNeededSubstateByte) {
    return const MachineStateSnapshot(
      state: MachineState.idle,
      substate: MachineSubstate.pumpPurgeNeeded,
    );
  }
  final unsupported =
      (!bengle && rawState == De1StateEnum.pistonPurge) ||
      (!guidedDescale &&
          (rawState == De1StateEnum.cooldown ||
              rawState == De1StateEnum.waterPathRinse));
  final state = unsupported ? De1StateEnum.unknown : rawState;
  final subState =
      De1SubState.fromHexValue(substateByte) ?? De1SubState.noState;
  return MachineStateSnapshot(
    state: mapDe1ToMachineState(state),
    substate: mapDe1SubToMachineSubstate(subState),
  );
}

MachineSubstate? _mapGuidedDescaleSubstate(
  De1StateEnum rawState,
  int substateByte,
) {
  if (rawState == De1StateEnum.idle) {
    return switch (substateByte) {
      _descalePendingSubstateByte => MachineSubstate.descalePending,
      _errorTooHotForDescaleSubstateByte =>
        MachineSubstate.errorTooHotForDescale,
      _ => null,
    };
  }
  if (!isGuidedDescaleState(rawState) ||
      substateByte >= _firstErrorSubstateByte) {
    return null;
  }
  return mapDe1GuidedDescaleStep(substateByte);
}

MachineSubstate mapDe1GuidedDescaleStep(int rawStep) =>
    switch (De1GuidedDescaleStep.fromHexValue(rawStep)) {
      De1GuidedDescaleStep.precheck => MachineSubstate.descalePrecheck,
      De1GuidedDescaleStep.cool => MachineSubstate.descaleCool,
      De1GuidedDescaleStep.acidIn => MachineSubstate.descaleAcidIn,
      De1GuidedDescaleStep.acidCharge => MachineSubstate.descaleAcidCharge,
      De1GuidedDescaleStep.acidPass => MachineSubstate.descaleAcidPass,
      De1GuidedDescaleStep.waterIn => MachineSubstate.descaleWaterIn,
      De1GuidedDescaleStep.rinse => MachineSubstate.descaleRinse,
      De1GuidedDescaleStep.finalWater => MachineSubstate.descaleFinalWater,
      De1GuidedDescaleStep.done => MachineSubstate.descaleDone,
      De1GuidedDescaleStep.serviceHold => MachineSubstate.descaleServiceHold,
      null => MachineSubstate.idle,
    };

MachineSubstate mapDe1PistonPurgeStage(int rawStage) {
  switch (De1PistonPurgeStage.fromHexValue(rawStage)) {
    case De1PistonPurgeStage.check:
      return MachineSubstate.purgeCheck;
    case De1PistonPurgeStage.open:
      return MachineSubstate.purgeOpen;
    case De1PistonPurgeStage.fill:
      return MachineSubstate.purgeFill;
    case De1PistonPurgeStage.fast:
      return MachineSubstate.purgeFast;
    case De1PistonPurgeStage.bottom:
      return MachineSubstate.purgeBottom;
    case De1PistonPurgeStage.retractM1:
      return MachineSubstate.purgeRetractM1;
    case De1PistonPurgeStage.walkM1:
      return MachineSubstate.purgeWalkM1;
    case De1PistonPurgeStage.seatM1:
      return MachineSubstate.purgeSeatM1;
    case De1PistonPurgeStage.retractM2:
      return MachineSubstate.purgeRetractM2;
    case De1PistonPurgeStage.walkM2:
      return MachineSubstate.purgeWalkM2;
    case De1PistonPurgeStage.seatM2:
      return MachineSubstate.purgeSeatM2;
    case De1PistonPurgeStage.retractSlow:
      return MachineSubstate.purgeRetractSlow;
    case De1PistonPurgeStage.flush:
      return MachineSubstate.purgeFlush;
    case De1PistonPurgeStage.done:
      return MachineSubstate.purgeDone;
    case null:
      return MachineSubstate.purgeUnknown;
  }
}

MachineSubstate mapDe1SubToMachineSubstate(De1SubState de1SubState) {
  switch (de1SubState) {
    case De1SubState.noState:
    case De1SubState.userNotPresent:
    case De1SubState.pumpPurgeNeeded:
      return MachineSubstate.idle;
    case De1SubState.refillStopped:
      return MachineSubstate.refillStopped;

    case De1SubState.pausedSteam:
      return MachineSubstate.pausedSteam;
    case De1SubState.puffing:
      return MachineSubstate.puffing;
    case De1SubState.pumpZeroing:
      return MachineSubstate.pumpZeroing;

    case De1SubState.heatWaterTank:
    case De1SubState.heatWaterHeater:
    case De1SubState.stabilizeMixTemp:
      return MachineSubstate.preparingForShot;

    case De1SubState.preInfuse:
      return MachineSubstate.preinfusion;

    case De1SubState.pour:
    case De1SubState.steaming:
      return MachineSubstate.pouring;

    case De1SubState.end:
      return MachineSubstate.pouringDone;

    case De1SubState.cleanInit:
    case De1SubState.descaleInt:
      return MachineSubstate.cleaningStart;

    case De1SubState.cleanFillGroup:
    case De1SubState.cleanGroup:
    case De1SubState.descaleFillGroup:
    case De1SubState.descaleGroup:
    case De1SubState.descaleReturn:
      return MachineSubstate.cleaningGroup;

    case De1SubState.cleanSoak:
      return MachineSubstate.cleanSoaking;

    case De1SubState.descaleSteam:
      return MachineSubstate.cleaningSteam;

    case De1SubState.errorNaN:
      return MachineSubstate.errorNaN;
    case De1SubState.errorInf:
      return MachineSubstate.errorInf;
    case De1SubState.errorGeneric:
      return MachineSubstate.errorGeneric;
    case De1SubState.errorAcc:
      return MachineSubstate.errorAcc;
    case De1SubState.errorTSensor:
      return MachineSubstate.errorTSensor;
    case De1SubState.errorPSensor:
      return MachineSubstate.errorPSensor;
    case De1SubState.errorWLevel:
      return MachineSubstate.errorWLevel;
    case De1SubState.errorDip:
      return MachineSubstate.errorDip;
    case De1SubState.errorAssertion:
      return MachineSubstate.errorAssertion;
    case De1SubState.errorUnsafe:
      return MachineSubstate.errorUnsafe;
    case De1SubState.errorInvalidParam:
      return MachineSubstate.errorInvalidParam;
    case De1SubState.errorFlash:
      return MachineSubstate.errorFlash;
    case De1SubState.errorOOM:
      return MachineSubstate.errorOOM;
    case De1SubState.errorDeadline:
      return MachineSubstate.errorDeadline;
    case De1SubState.errorHiCurrent:
      return MachineSubstate.errorHiCurrent;
    case De1SubState.errorLoCurrent:
      return MachineSubstate.errorLoCurrent;
    case De1SubState.errorBootFill:
      return MachineSubstate.errorBootFill;
    case De1SubState.errorNoAC:
      return MachineSubstate.errorNoAC;
    case De1SubState.errorPumpZero:
      return MachineSubstate.errorPumpZero;
    case De1SubState.errorPumpNeedsCalibration:
      return MachineSubstate.errorPumpNeedsCalibration;
    case De1SubState.errorFrontSwitchOff:
      return MachineSubstate.errorFrontSwitchOff;
    case De1SubState.errorPumpFault:
      return MachineSubstate.errorPumpFault;
    case De1SubState.errorPumpSilent:
      return MachineSubstate.errorPumpSilent;
  }
}
