import 'package:reaprime/src/models/device/machine.dart';

abstract interface class MachineStateSource {
  Stream<MachineStateSnapshot> get machineStates;
}

/// False from the start of a shot until its pour is done. Gives no value
/// until [machine] reports its state on the present connection. See
/// `doc/Profiles.md`, "Upload hold during a shot".
Stream<bool> profileUploadSafe(Machine machine) =>
    _machineStatesOf(machine).map((machine) => !_shotRuns(machine)).distinct();

Stream<MachineStateSnapshot> _machineStatesOf(Machine machine) =>
    machine is MachineStateSource
    ? (machine as MachineStateSource).machineStates
    : machine.currentSnapshot.map((snapshot) => snapshot.state);

bool _shotRuns(MachineStateSnapshot machine) =>
    machine.state == MachineState.espresso &&
    machine.substate != MachineSubstate.pouringDone;
