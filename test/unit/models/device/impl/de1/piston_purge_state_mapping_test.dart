import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.utils.dart';
import 'package:reaprime/src/models/device/machine.dart';

void main() {
  group('machine state 0x17 PistonPurge', () {
    test('decodes to MachineState.pistonPurge', () {
      final state = De1StateEnum.fromHexValue(0x17);
      expect(state, De1StateEnum.pistonPurge);
      expect(mapDe1ToMachineState(state), MachineState.pistonPurge);
    });

    test('encodes MachineState.pistonPurge as request byte 0x17', () {
      expect(
        De1StateEnum.fromMachineState(MachineState.pistonPurge).hexValue,
        0x17,
      );
    });

    const stages = <int, MachineSubstate>{
      1: MachineSubstate.pistonPurgeCheck,
      2: MachineSubstate.pistonPurgeOpen,
      3: MachineSubstate.pistonPurgeFill,
      4: MachineSubstate.pistonPurgeFast,
      5: MachineSubstate.pistonPurgeBottom,
      6: MachineSubstate.pistonPurgeRetractM1,
      7: MachineSubstate.pistonPurgeWalkM1,
      8: MachineSubstate.pistonPurgeSeatM1,
      9: MachineSubstate.pistonPurgeRetractM2,
      10: MachineSubstate.pistonPurgeWalkM2,
      11: MachineSubstate.pistonPurgeSeatM2,
      12: MachineSubstate.pistonPurgeRetractSlow,
      13: MachineSubstate.pistonPurgeFlush,
      14: MachineSubstate.pistonPurgeDone,
    };
    for (final entry in stages.entries) {
      test('substate ${entry.key} decodes by the state to '
          '${entry.value.name}', () {
        expect(
          mapDe1StateSubstate(De1StateEnum.pistonPurge, entry.key),
          entry.value,
        );
      });
    }

    test('the same substate numbers keep their meaning in other states', () {
      expect(
        mapDe1StateSubstate(De1StateEnum.espresso, 1),
        MachineSubstate.preparingForShot,
      );
      expect(
        mapDe1StateSubstate(De1StateEnum.clean, 13),
        MachineSubstate.cleaningStart,
      );
    });

    for (final raw in [0, 15, 26, 200, 255]) {
      test('substate $raw in state 0x17 stays safe (idle)', () {
        expect(
          mapDe1StateSubstate(De1StateEnum.pistonPurge, raw),
          MachineSubstate.idle,
        );
      });
    }
  });

  group('Idle substate 26 PumpPurgeNeeded', () {
    test('decodes to MachineSubstate.pumpPurgeNeeded in Idle', () {
      expect(De1SubState.fromHexValue(26), De1SubState.pumpPurgeNeeded);
      expect(
        mapDe1StateSubstate(De1StateEnum.idle, 26),
        MachineSubstate.pumpPurgeNeeded,
      );
    });

    test('an error substate still wins in Idle', () {
      expect(
        mapDe1StateSubstate(De1StateEnum.idle, 219),
        MachineSubstate.errorPumpNeedsCalibration,
      );
    });

    test('an unknown substate in Idle stays idle', () {
      expect(mapDe1StateSubstate(De1StateEnum.idle, 27), MachineSubstate.idle);
    });
  });
}
