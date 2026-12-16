part of 'unified_de1.dart';

mixin PistonPurgeCapability on UnifiedDe1 implements PistonPurgeInterface {
  static const _readAttemptTimeout = Duration(seconds: 4);
  static const _readOuterTimeout = Duration(milliseconds: 4500);
  static const _idleStateByte = 0x02;
  static const _busyStateByte = 0x03;

  bool _pistonPurgeSupported = false;
  final BehaviorSubject<PistonPurgeStatus?> _pistonPurgeStatus =
      BehaviorSubject<PistonPurgeStatus?>.seeded(null);
  StreamSubscription<ByteData>? _purgeStateSub;
  Timer? _purgePollTimer;
  int? _lastPurgeStateKey;
  bool _purgeReadInFlight = false;
  bool _purgeReadAgain = false;
  int _purgeMonitorGeneration = 0;

  Duration get pistonPurgeStatusPollInterval;

  @override
  bool get pistonPurgeSupported => _pistonPurgeSupported;

  @override
  PistonPurgeStatus? get latestPistonPurgeStatus => _pistonPurgeStatus.value;

  @override
  Stream<PistonPurgeStatus?> get pistonPurgeStatus => _pistonPurgeStatus.stream;

  @visibleForTesting
  bool get pistonPurgeMonitorRunning =>
      _purgePollTimer != null || _purgeStateSub != null;

  @override
  @protected
  int get appFeatureFlagWord =>
      super.appFeatureFlagWord |
      (_pistonPurgeSupported ? appFeatureFlagPistonPurgeState : 0);

  @override
  @protected
  Future<void> readConnectCapabilities() async {
    await super.readConnectCapabilities();
    _pistonPurgeSupported =
        isBengle && (await _readFeatureCaps() & featureCapsPistonPurgeBit) != 0;
  }

  Future<int> _readFeatureCaps() async {
    try {
      return await _mmrRead(
            MMRItem.featureCaps,
            timeout: _readAttemptTimeout,
            retries: 0,
          )
          .then(_unpackMMRInt)
          .catchError((Object _) => 0)
          .timeout(_readOuterTimeout, onTimeout: () => 0);
    } catch (_) {
      return 0;
    }
  }

  @override
  Future<void> requestPistonPurge() => requestState(MachineState.pistonPurge);

  @protected
  Future<void> startPistonPurgeMonitor() async {
    final generation = _purgeMonitorGeneration + 1;
    await stopPistonPurgeMonitor();
    if (!_pistonPurgeSupported || generation != _purgeMonitorGeneration) {
      return;
    }
    _lastPurgeStateKey = _purgeStateKey(_transport.latestStateInfo);
    await _readPurgeStatus();
    if (generation != _purgeMonitorGeneration) return;
    _purgeStateSub = _transport.state.listen(_onPurgeStateFrame);
    _purgePollTimer = Timer.periodic(
      pistonPurgeStatusPollInterval,
      (_) => _pollPurgeStatus(),
    );
  }

  @protected
  Future<void> stopPistonPurgeMonitor() async {
    _purgeMonitorGeneration++;
    _purgePollTimer?.cancel();
    _purgePollTimer = null;
    await _purgeStateSub?.cancel();
    _purgeStateSub = null;
    _lastPurgeStateKey = null;
    if (!_pistonPurgeStatus.isClosed && _pistonPurgeStatus.value != null) {
      _pistonPurgeStatus.add(null);
    }
  }

  @protected
  Future<void> disposePistonPurge() async {
    await stopPistonPurgeMonitor();
    if (!_pistonPurgeStatus.isClosed) await _pistonPurgeStatus.close();
  }

  int? _purgeStateKey(ByteData? frame) {
    if (frame == null || frame.lengthInBytes < 2) return null;
    return frame.getUint8(0) << 8 | frame.getUint8(1);
  }

  bool _isIdleOrBusy(int? key) {
    if (key == null) return false;
    final state = key >> 8;
    return state == _idleStateByte || state == _busyStateByte;
  }

  void _onPurgeStateFrame(ByteData frame) {
    final key = _purgeStateKey(frame);
    if (key == null || key == _lastPurgeStateKey) return;
    _lastPurgeStateKey = key;
    if (_firmwareUpdateState != FirmwareUpdateState.idle) return;
    if (_isIdleOrBusy(key)) unawaited(_readPurgeStatus());
  }

  void _pollPurgeStatus() {
    if (_firmwareUpdateState != FirmwareUpdateState.idle) return;
    if (!_isIdleOrBusy(_purgeStateKey(_transport.latestStateInfo))) return;
    unawaited(_readPurgeStatus());
  }

  Future<void> _readPurgeStatus() async {
    if (_purgeReadInFlight) {
      _purgeReadAgain = true;
      return;
    }
    _purgeReadInFlight = true;
    try {
      do {
        _purgeReadAgain = false;
        await _readPurgeStatusOnce();
      } while (_purgeReadAgain && _purgeStateSub != null);
    } finally {
      _purgeReadInFlight = false;
    }
  }

  Future<void> _readPurgeStatusOnce() async {
    final generation = _purgeMonitorGeneration;
    final word =
        await _mmrRead(
              MMRItem.pumpPurgeStatus,
              timeout: _readAttemptTimeout,
              retries: 0,
            )
            .then<int?>(_unpackMMRInt)
            .catchError((Object e) {
              _log.fine('PumpPurgeStatus read failed: $e');
              return null;
            })
            .timeout(_readOuterTimeout, onTimeout: () => null);
    if (word == null || generation != _purgeMonitorGeneration) return;
    final status = PistonPurgeStatus.fromWord(word);
    if (!_pistonPurgeStatus.isClosed && status != _pistonPurgeStatus.value) {
      _pistonPurgeStatus.add(status);
    }
  }
}
