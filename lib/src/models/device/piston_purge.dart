const int featureCapsPistonPurgeBit = 0x2;

const int appFeatureFlagUserNotPresent = 0x1;

const int appFeatureFlagPistonPurgeState = 0x4;

enum PistonPurgeStage {
  check(1),
  open(2),
  fill(3),
  fast(4),
  bottom(5),
  retractM1(6),
  walkM1(7),
  seatM1(8),
  retractM2(9),
  walkM2(10),
  seatM2(11),
  retractSlow(12),
  flush(13),
  done(14);

  final int substate;

  const PistonPurgeStage(this.substate);

  static PistonPurgeStage? fromSubstate(int substate) {
    for (final stage in values) {
      if (stage.substate == substate) return stage;
    }
    return null;
  }
}

enum PistonPurgeCause {
  none,
  transport,
  reserved,
  service,
  readError,
  unknown;

  static PistonPurgeCause fromCode(int code) => switch (code) {
    0 => none,
    1 => transport,
    2 || 3 => reserved,
    4 => service,
    5 => readError,
    _ => unknown,
  };
}

enum PistonPurgeResult {
  none,
  done,
  timeLimit,
  stopped,
  interrupted,
  needsSetup,
  notReady,
  oldFirmware,
  stepFailed,
  overPressure,
  outletBlocked,
  sensorFault,
  lowWater,
  pumpFault,
  unknown;

  static PistonPurgeResult fromCode(int code) =>
      code >= 0 && code < unknown.index ? values[code] : unknown;
}

class PistonPurgeStatus {
  PistonPurgeStatus.fromWord(int word) : raw = word & 0xFFFFFFFF;

  final int raw;

  int get flagByte => raw & 0xFF;
  int get causeCode => (raw >> 8) & 0xFF;
  int get stageCode => (raw >> 16) & 0xFF;
  int get lastResultCode => (raw >> 24) & 0xFF;

  bool get purgeRequired => flagByte != 0;
  PistonPurgeCause get cause => PistonPurgeCause.fromCode(causeCode);
  PistonPurgeStage? get stage => PistonPurgeStage.fromSubstate(stageCode);
  PistonPurgeResult get lastResult =>
      PistonPurgeResult.fromCode(lastResultCode);

  String? get _stageName {
    if (stageCode == 0) return null;
    return stage?.name ?? _unknownName(stageCode);
  }

  String get _causeName =>
      cause == PistonPurgeCause.unknown ? _unknownName(causeCode) : cause.name;

  String get _lastResultName => lastResult == PistonPurgeResult.unknown
      ? _unknownName(lastResultCode)
      : lastResult.name;

  static String _unknownName(int code) => 'unknown ($code)';

  Map<String, dynamic> toJson() => {
    'purgeRequired': purgeRequired,
    'cause': _causeName,
    'causeCode': causeCode,
    'stage': _stageName,
    'stageCode': stageCode,
    'lastResult': _lastResultName,
    'lastResultCode': lastResultCode,
    'raw': raw,
  };

  @override
  bool operator ==(Object other) =>
      other is PistonPurgeStatus && other.raw == raw;

  @override
  int get hashCode => raw.hashCode;

  @override
  String toString() => 'PistonPurgeStatus(${toJson()})';
}

abstract interface class PistonPurgeInterface {
  bool get pistonPurgeSupported;

  PistonPurgeStatus? get latestPistonPurgeStatus;

  Stream<PistonPurgeStatus?> get pistonPurgeStatus;

  Future<void> requestPistonPurge();
}

class PistonPurgeUnsupportedException implements Exception {
  const PistonPurgeUnsupportedException();

  @override
  String toString() =>
      'Piston Purge is not supported by the connected machine '
      '(FeatureCaps bit 1 is clear, or the machine is not a Bengle)';
}
