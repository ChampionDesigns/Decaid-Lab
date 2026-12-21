import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.utils.dart';
import 'package:reaprime/src/models/device/machine.dart';

MachineSubstate _substate(De1StateEnum state, int raw) =>
    mapDe1StateInfoToMachineStateSnapshot(
      stateByte: state.hexValue,
      substateByte: raw,
      bengle: true,
    ).substate;

void main() {
  group('machine state 0x17 PistonPurge', () {
    test('decodes to MachineState.pistonPurge', () {
      final state = De1StateEnum.fromHexValue(0x17);
      expect(state, De1StateEnum.pistonPurge);
      expect(mapDe1ToMachineState(state), MachineState.pistonPurge);
    });

    test('request byte 0x17 is sent only by the negotiated start', () {
      expect(De1StateEnum.pistonPurge.hexValue, 0x17);
      expect(
        () => De1StateEnum.fromMachineState(MachineState.pistonPurge),
        throwsUnsupportedError,
      );
    });

    const stages = <int, MachineSubstate>{
      1: MachineSubstate.purgeCheck,
      2: MachineSubstate.purgeOpen,
      3: MachineSubstate.purgeFill,
      4: MachineSubstate.purgeFast,
      5: MachineSubstate.purgeBottom,
      6: MachineSubstate.purgeRetractM1,
      7: MachineSubstate.purgeWalkM1,
      8: MachineSubstate.purgeSeatM1,
      9: MachineSubstate.purgeRetractM2,
      10: MachineSubstate.purgeWalkM2,
      11: MachineSubstate.purgeSeatM2,
      12: MachineSubstate.purgeRetractSlow,
      13: MachineSubstate.purgeFlush,
      14: MachineSubstate.purgeDone,
    };
    for (final entry in stages.entries) {
      test('substate ${entry.key} decodes by the state to '
          '${entry.value.name}', () {
        expect(_substate(De1StateEnum.pistonPurge, entry.key), entry.value);
      });
    }

    test('the same substate numbers keep their meaning in other states', () {
      expect(
        _substate(De1StateEnum.espresso, 1),
        MachineSubstate.preparingForShot,
      );
      expect(_substate(De1StateEnum.clean, 13), MachineSubstate.cleaningStart);
    });

    for (final raw in [0, 15, 26, 200, 255]) {
      test('substate $raw in state 0x17 maps to purgeUnknown', () {
        expect(
          _substate(De1StateEnum.pistonPurge, raw),
          MachineSubstate.purgeUnknown,
        );
      });
    }
  });

  group('Idle substate 26 PumpPurgeNeeded', () {
    test('decodes to MachineSubstate.pumpPurgeNeeded in Idle', () {
      expect(De1SubState.fromHexValue(26), De1SubState.pumpPurgeNeeded);
      expect(_substate(De1StateEnum.idle, 26), MachineSubstate.pumpPurgeNeeded);
    });

    test('an error substate still wins in Idle', () {
      expect(
        _substate(De1StateEnum.idle, 219),
        MachineSubstate.errorPumpNeedsCalibration,
      );
    });

    test('an unknown substate in Idle stays idle', () {
      expect(_substate(De1StateEnum.idle, 27), MachineSubstate.idle);
    });
  });
}
