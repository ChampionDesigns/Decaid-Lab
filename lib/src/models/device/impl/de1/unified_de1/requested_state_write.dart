import 'dart:collection';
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

final class StateWriteTicket {
  final int stopEpoch;
  final bool pumpStart;
  final bool stop;
  final int? stateSequence;
  final String label;
  bool _withdrawn = false;

  StateWriteTicket._(
    this.stopEpoch,
    this.pumpStart,
    this.stop,
    this.stateSequence,
    this.label,
  );
}

final class StopEpoch {
  static const int recentStateWriteWindow = 32;

  int _value = 0;
  int _stateSequence = 0;
  final ListQueue<StateWriteTicket> _recentStateWrites = ListQueue();

  StateWriteTicket admit(
    LogicalEndpoint endpoint,
    List<int> data, {
    String? label,
  }) {
    final stop = isStopStateWrite(endpoint, data);
    if (stop) _value++;
    final stateWrite = endpoint == Endpoint.requestedState && data.isNotEmpty;
    final ticket = StateWriteTicket._(
      _value,
      isPumpStartStateWrite(endpoint, data),
      stop,
      stateWrite ? ++_stateSequence : null,
      label ?? _describe(endpoint, data),
    );
    if (stateWrite) _remember(ticket);
    return ticket;
  }

  void raise() => _value++;

  bool overtook(StateWriteTicket ticket) =>
      ticket.pumpStart && ticket.stopEpoch != _value;

  void withdraw(StateWriteTicket ticket) => ticket._withdrawn = true;

  bool newerStateWriteStands(StateWriteTicket ticket) {
    final sequence = ticket.stateSequence;
    if (sequence == null) return false;
    if (_recentStateWrites.isEmpty ||
        _recentStateWrites.first.stateSequence! > sequence) {
      return sequence != _stateSequence;
    }
    return _recentStateWrites.any(
      (other) => other.stateSequence! > sequence && !other._withdrawn,
    );
  }

  void _remember(StateWriteTicket ticket) {
    _recentStateWrites.addLast(ticket);
    while (_recentStateWrites.length > recentStateWriteWindow) {
      _recentStateWrites.removeFirst();
    }
  }

  static String _describe(LogicalEndpoint endpoint, List<int> data) {
    final first = data.isEmpty
        ? ''
        : ' 0x${data.first.toRadixString(16).padLeft(2, '0')}';
    return '${endpoint.name}$first write';
  }
}
