import 'dart:async';
import 'dart:convert';

import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/transport/logical_endpoint.dart';

final Set<int> stopStateBytes = {
  De1StateEnum.sleep.hexValue,
  De1StateEnum.idle.hexValue,
};

final Set<int> pumpStartStateBytes = {
  for (final state in const [
    De1StateEnum.espresso,
    De1StateEnum.steam,
    De1StateEnum.hotWater,
    De1StateEnum.hotWaterRinse,
    De1StateEnum.steamRinse,
    De1StateEnum.pistonPurge,
    De1StateEnum.clean,
    De1StateEnum.descale,
    De1StateEnum.cooldown,
    De1StateEnum.waterPathRinse,
    De1StateEnum.airPurge,
    De1StateEnum.skipToNext,
    De1StateEnum.shortCal,
    De1StateEnum.selfTest,
  ])
    state.hexValue,
};

bool isStopStateWrite(LogicalEndpoint endpoint, List<int> data) =>
    endpoint == Endpoint.requestedState &&
    data.isNotEmpty &&
    stopStateBytes.contains(data.first);

bool isPumpStartStateWrite(LogicalEndpoint endpoint, List<int> data) =>
    endpoint == Endpoint.requestedState &&
    data.isNotEmpty &&
    pumpStartStateBytes.contains(data.first);

bool isSerialStopCommand(List<int> line) {
  final prefix = '<${Endpoint.requestedState.representation}>';
  if (line.length < prefix.length + 2) return false;
  final String head;
  try {
    head = ascii.decode(line.sublist(0, prefix.length + 2));
  } on FormatException {
    return false;
  }
  if (!head.startsWith(prefix)) return false;
  final state = int.tryParse(head.substring(prefix.length), radix: 16);
  return state != null && stopStateBytes.contains(state);
}

enum _StateWritePhase { admitted, dispatched, mayBeOnWire, withdrawn }

final class StateWriteTicket {
  final int stopEpoch;
  final bool pumpStart;
  final bool stop;
  final int? stateSequence;
  final String label;
  _StateWritePhase _phase = _StateWritePhase.admitted;

  StateWriteTicket._(
    this.stopEpoch,
    this.pumpStart,
    this.stop,
    this.stateSequence,
    this.label,
  );

  bool _isNewerStateWriteThan(int sequence) {
    final own = stateSequence;
    return own != null && own > sequence;
  }
}

final class StopEpoch {
  int _value = 0;
  int _stateSequence = 0;
  int _newestStateWriteOnWire = 0;
  int _newestPumpStartOnWire = 0;
  final Set<StateWriteTicket> _dispatchedStateWrites = {};
  Completer<void>? _dispatchEnded;

  StateWriteTicket admit(
    LogicalEndpoint endpoint,
    List<int> data, {
    String? label,
  }) {
    final stop = isStopStateWrite(endpoint, data);
    if (stop) _value++;
    final stateWrite = endpoint == Endpoint.requestedState && data.isNotEmpty;
    return StateWriteTicket._(
      _value,
      isPumpStartStateWrite(endpoint, data),
      stop,
      stateWrite ? ++_stateSequence : null,
      label ?? _describe(endpoint, data),
    );
  }

  void raise() => _value++;

  bool overtook(StateWriteTicket ticket) =>
      ticket.pumpStart && ticket.stopEpoch != _value;

  void dispatch(StateWriteTicket ticket) {
    if (ticket.stateSequence == null) return;
    ticket._phase = _StateWritePhase.dispatched;
    _dispatchedStateWrites.add(ticket);
  }

  void returnUnsent(StateWriteTicket ticket) {
    if (ticket._phase != _StateWritePhase.dispatched) return;
    ticket._phase = _StateWritePhase.admitted;
    _endDispatch(ticket);
  }

  void markMayBeOnWire(StateWriteTicket ticket) {
    final sequence = ticket.stateSequence;
    if (sequence == null) return;
    ticket._phase = _StateWritePhase.mayBeOnWire;
    if (sequence > _newestStateWriteOnWire) _newestStateWriteOnWire = sequence;
    if (ticket.pumpStart && sequence > _newestPumpStartOnWire) {
      _newestPumpStartOnWire = sequence;
    }
    _endDispatch(ticket);
  }

  void withdraw(StateWriteTicket ticket) {
    if (ticket._phase == _StateWritePhase.mayBeOnWire) return;
    ticket._phase = _StateWritePhase.withdrawn;
    _endDispatch(ticket);
  }

  bool newerStateWriteStands(
    StateWriteTicket ticket, {
    bool pumpStartsOnly = false,
  }) {
    final sequence = ticket.stateSequence;
    if (sequence == null) return false;
    final newest = pumpStartsOnly
        ? _newestPumpStartOnWire
        : _newestStateWriteOnWire;
    return newest > sequence;
  }

  Future<void>? newerDispatchEnded(
    StateWriteTicket ticket, {
    bool pumpStartsOnly = false,
  }) {
    final sequence = ticket.stateSequence;
    if (sequence == null) return null;
    if (!_dispatchedStateWrites.any(
      (o) =>
          (!pumpStartsOnly || o.pumpStart) &&
          o._isNewerStateWriteThan(sequence),
    )) {
      return null;
    }
    return (_dispatchEnded ??= Completer<void>()).future;
  }

  void _endDispatch(StateWriteTicket ticket) {
    if (!_dispatchedStateWrites.remove(ticket)) return;
    final ended = _dispatchEnded;
    _dispatchEnded = null;
    ended?.complete();
  }

  static String _describe(LogicalEndpoint endpoint, List<int> data) {
    final first = data.isEmpty
        ? ''
        : ' 0x${data.first.toRadixString(16).padLeft(2, '0')}';
    return '${endpoint.name}$first write';
  }
}
