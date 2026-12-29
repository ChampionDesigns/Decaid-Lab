import 'dart:typed_data';

import 'package:reaprime/src/models/device/machine.dart';

const int kAppGuidedDescaleFeatureBit = 0x08;
const int kGuidedDescaleFeatureCapsBit = 0x04;
const int kGuidedDescaleStatusLength = 16;
const int kGuidedDescaleRecordLength = 32;
const int kGuidedDescaleMinAction = 1;
const int kGuidedDescaleMaxAction = 9;
const Set<int> _tankPrompts = {2, 4, 5, 8};

const Set<MachineState> guidedDescaleOnlyStates = {
  MachineState.cooldown,
  MachineState.waterPathRinse,
};

enum GuidedDescalePhase {
  cooldown({MachineState.idle}),
  acid({MachineState.idle, MachineState.needsWater}),
  rinse({MachineState.idle, MachineState.needsWater, MachineState.busy});

  const GuidedDescalePhase(this.permittedStates);

  final Set<MachineState> permittedStates;
}

int? _byteOrNull(int value) => value == 0xFF ? null : value;

int? _wordOrNull(int value) => value == 0xFFFF ? null : value;

int? _pauseSecondsOrNull(int value) =>
    value == 0 || value == 0xFF ? null : value * 5;

double? _flowOrNull(int value) => value == 0xFF ? null : value / 20;

ByteData _payloadView(List<int> payload, int length, String label) {
  if (payload.length != length) {
    throw GuidedDescaleProtocolException(
      '$label has ${payload.length} bytes, expected $length',
    );
  }
  return ByteData.sublistView(Uint8List.fromList(payload));
}

class GuidedDescaleStatus {
  const GuidedDescaleStatus({
    required this.step,
    required this.prompt,
    required this.promptNumber,
    required this.passes,
    required this.acidFlag,
    required this.exposure,
    required this.heatersLocked,
    required this.recommendedLevel,
    required this.cause,
    required this.minutesLeft,
    required this.progress,
    required this.flowReference,
    required this.flowFirst,
    required this.flowLast,
    required this.lastFlow,
    required this.plannedPause,
    required this.plannedPauseSeconds,
    required this.tankCheck,
  });

  factory GuidedDescaleStatus.decode(List<int> payload) {
    final data = _payloadView(
      payload,
      kGuidedDescaleStatusLength,
      'DescaleStatus',
    );
    final locks = data.getUint8(4);
    final prompt = data.getUint8(1);
    final pauseOrTank = data.getUint8(15);
    final pause = prompt == 0 ? pauseOrTank : 0;
    return GuidedDescaleStatus(
      step: data.getUint8(0),
      prompt: prompt,
      promptNumber: data.getUint8(2),
      passes: data.getUint8(3) >> 4,
      acidFlag: (locks & 0x01) != 0,
      exposure: (locks >> 1) & 0x03,
      heatersLocked: (locks & 0x08) != 0,
      recommendedLevel: (locks >> 4) & 0x03,
      cause: data.getUint8(5),
      minutesLeft: _byteOrNull(data.getUint8(6)),
      progress: _byteOrNull(data.getUint8(7)),
      flowReference: _wordOrNull(data.getUint16(8, Endian.little)),
      flowFirst: _wordOrNull(data.getUint16(10, Endian.little)),
      flowLast: _wordOrNull(data.getUint16(12, Endian.little)),
      lastFlow: _flowOrNull(data.getUint8(14)),
      plannedPause: pause != 0,
      plannedPauseSeconds: _pauseSecondsOrNull(pause),
      tankCheck: _tankPrompts.contains(prompt) && pauseOrTank != 0
          ? pauseOrTank
          : null,
    );
  }

  final int step;
  final int prompt;
  final int promptNumber;
  final int passes;
  final bool acidFlag;
  final int exposure;
  final bool heatersLocked;
  final int recommendedLevel;
  final int cause;
  final int? minutesLeft;
  final int? progress;
  final int? flowReference;
  final int? flowFirst;
  final int? flowLast;
  final double? lastFlow;
  final bool plannedPause;
  final int? plannedPauseSeconds;
  final int? tankCheck;

  bool get permitsAutomaticStateRequest => step == 0 && !acidFlag;

  Map<String, dynamic> toJson() => {
    'step': step,
    'prompt': prompt,
    'promptNumber': promptNumber,
    'passes': passes,
    'acidFlag': acidFlag,
    'exposure': exposure,
    'heatersLocked': heatersLocked,
    'recommendedLevel': recommendedLevel,
    'cause': cause,
    'minutesLeft': minutesLeft,
    'progress': progress,
    'flowReference': flowReference,
    'flowFirst': flowFirst,
    'flowLast': flowLast,
    'lastFlow': lastFlow,
    'plannedPause': plannedPause,
    'plannedPauseSeconds': plannedPauseSeconds,
    'tankCheck': tankCheck,
  };
}

class GuidedDescaleVolumes {
  const GuidedDescaleVolumes({
    required this.steam,
    required this.group,
    required this.spigot,
    required this.returnPath,
  });

  factory GuidedDescaleVolumes._decode(ByteData data, int offset) =>
      GuidedDescaleVolumes(
        steam: data.getUint16(offset, Endian.little),
        group: data.getUint16(offset + 2, Endian.little),
        spigot: data.getUint16(offset + 4, Endian.little),
        returnPath: data.getUint16(offset + 6, Endian.little),
      );

  final int steam;
  final int group;
  final int spigot;
  final int returnPath;

  Map<String, dynamic> toJson() => {
    'steam': steam,
    'group': group,
    'spigot': spigot,
    'return': returnPath,
  };
}

class GuidedDescaleRecord {
  const GuidedDescaleRecord({
    required this.result,
    this.passes,
    this.step,
    this.cause,
    this.exposure,
    this.acidMinutes,
    this.acidVolume,
    this.rinseVolume,
    this.restrictionBefore,
    this.restrictionAfter,
    this.flowBefore,
    this.flowAfter,
    this.message,
    this.sessionCount,
  });

  const GuidedDescaleRecord.none() : this(result: 0);

  factory GuidedDescaleRecord.decode(List<int> payload) {
    final data = _payloadView(
      payload,
      kGuidedDescaleRecordLength,
      'DescaleRecord',
    );
    final format = data.getUint8(0);
    if (format == 0) return const GuidedDescaleRecord.none();
    if (format != 1) {
      throw GuidedDescaleProtocolException(
        'DescaleRecord format $format is not known',
      );
    }
    return GuidedDescaleRecord(
      result: data.getUint8(1),
      passes: data.getUint8(2) >> 4,
      step: data.getUint8(3),
      cause: data.getUint8(4),
      exposure: data.getUint8(5),
      acidMinutes: _wordOrNull(data.getUint16(6, Endian.little)),
      acidVolume: GuidedDescaleVolumes._decode(data, 8),
      rinseVolume: GuidedDescaleVolumes._decode(data, 16),
      restrictionBefore: _wordOrNull(data.getUint16(24, Endian.little)),
      restrictionAfter: _wordOrNull(data.getUint16(26, Endian.little)),
      flowBefore: _flowOrNull(data.getUint8(28)),
      flowAfter: _flowOrNull(data.getUint8(29)),
      message: data.getUint8(30),
      sessionCount: data.getUint8(31),
    );
  }

  final int result;
  final int? passes;
  final int? step;
  final int? cause;
  final int? exposure;
  final int? acidMinutes;
  final GuidedDescaleVolumes? acidVolume;
  final GuidedDescaleVolumes? rinseVolume;
  final int? restrictionBefore;
  final int? restrictionAfter;
  final double? flowBefore;
  final double? flowAfter;
  final int? message;
  final int? sessionCount;

  Map<String, dynamic> toJson() => {
    'result': result,
    'passes': passes,
    'step': step,
    'cause': cause,
    'exposure': exposure,
    'acidMinutes': acidMinutes,
    'acidVolume': acidVolume?.toJson(),
    'rinseVolume': rinseVolume?.toJson(),
    'restrictionBefore': restrictionBefore,
    'restrictionAfter': restrictionAfter,
    'flowBefore': flowBefore,
    'flowAfter': flowAfter,
    'message': message,
    'sessionCount': sessionCount,
  };
}

abstract interface class GuidedDescaleCapability {
  bool get guidedDescaleSupported;

  bool get guidedDescaleReported;

  Future<GuidedDescaleStatus> readGuidedDescaleStatus();

  Future<GuidedDescaleRecord> readGuidedDescaleRecord();

  GuidedDescaleStartTicket beginGuidedDescaleStart(GuidedDescalePhase phase);

  Future<void> dispatchGuidedDescaleStart(GuidedDescaleStartTicket ticket);

  Future<void> sendGuidedDescaleCommand({
    required int action,
    required int promptNumber,
  });
}

final class GuidedDescaleStartTicket {
  GuidedDescaleStartTicket(this.phase);

  final GuidedDescalePhase phase;
  bool _dispatched = false;
  bool _cancelled = false;

  bool get dispatched => _dispatched;

  bool get isCancelled => _cancelled;

  void cancel() {
    if (!_dispatched) _cancelled = true;
  }

  void markDispatched() {
    if (_cancelled || _dispatched) {
      throw const GuidedDescaleStartCancelledException();
    }
    _dispatched = true;
  }
}

class GuidedDescaleUnsupportedException implements Exception {
  const GuidedDescaleUnsupportedException([
    this.message = 'guidedDescale is not supported',
  ]);

  final String message;

  @override
  String toString() => 'GuidedDescaleUnsupportedException: $message';
}

class GuidedDescaleRequiredException implements Exception {
  const GuidedDescaleRequiredException(this.state);

  final MachineState state;

  String get message =>
      '${state.name} starts only through the guided descale of this machine';

  @override
  String toString() => 'GuidedDescaleRequiredException: $message';
}

class GuidedDescaleProtocolException implements Exception {
  const GuidedDescaleProtocolException(this.message);

  final String message;

  @override
  String toString() => 'GuidedDescaleProtocolException: $message';
}

class GuidedDescaleSessionChangedException implements Exception {
  const GuidedDescaleSessionChangedException();

  @override
  String toString() =>
      'GuidedDescaleSessionChangedException: the machine session changed '
      'before the reply arrived';
}

class GuidedDescaleStateConflictException implements Exception {
  const GuidedDescaleStateConflictException(this.phase, this.state);

  final GuidedDescalePhase phase;
  final MachineState? state;

  @override
  String toString() =>
      'GuidedDescaleStateConflictException: ${phase.name} cannot start while '
      'the machine state is ${state?.name ?? 'unknown'}';
}

class GuidedDescaleStartPendingException implements Exception {
  const GuidedDescaleStartPendingException();

  @override
  String toString() =>
      'GuidedDescaleStartPendingException: a guided descale start is already '
      'pending';
}

class GuidedDescaleStartCancelledException implements Exception {
  const GuidedDescaleStartCancelledException();

  @override
  String toString() =>
      'GuidedDescaleStartCancelledException: the guided descale start was '
      'superseded before dispatch';
}

class GuidedDescaleStatusUnavailableException implements Exception {
  const GuidedDescaleStatusUnavailableException(this.cause);

  final Object cause;

  @override
  String toString() =>
      'GuidedDescaleStatusUnavailableException: the guided descale status '
      'could not be read ($cause)';
}
