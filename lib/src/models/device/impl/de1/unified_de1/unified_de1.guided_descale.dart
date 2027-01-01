part of 'unified_de1.dart';

const Duration _guidedDescaleReadTimeout = Duration(seconds: 2);

typedef _GuidedDescaleSession = ({
  Object owner,
  int generation,
  int epoch,
  int appFlags,
});

extension UnifiedDe1GuidedDescale on UnifiedDe1 {
  bool _guidedDescaleSessionCurrent(_GuidedDescaleSession? session) =>
      session != null &&
      session == _guidedDescaleSession &&
      _pistonPurgeBaseSessionCurrent(
        session.owner,
        session.generation,
        session.epoch,
      );

  bool get _guidedDescaleSupportedNow =>
      _guidedDescaleSessionCurrent(_guidedDescaleSession);

  int _applyFeatureCaps(
    int featureCaps, {
    required Object owner,
    required int generation,
    required int epoch,
  }) {
    _guidedDescaleReported = (featureCaps & kGuidedDescaleFeatureCapsBit) != 0;
    _groupCleaningSupported = (featureCaps & kGroupCleaningFeatureCapsBit) != 0;
    final appFlags = _appFeatureFlagsWord(
      includePistonPurge: (featureCaps & kPistonPurgeFeatureCapsBit) != 0,
      includeGuidedDescale: _guidedDescaleReported,
    );
    _guidedDescaleSession = _guidedDescaleReported
        ? (
            owner: owner,
            generation: generation,
            epoch: epoch,
            appFlags: appFlags,
          )
        : null;
    return appFlags;
  }

  void _clearGuidedDescale() {
    _guidedDescaleSession = null;
    _guidedDescaleAppFlagLost = false;
    _guidedDescaleStart?.cancel();
    _guidedDescaleStart = null;
  }

  void _cancelOwnedGuidedDescaleStart() {
    final ticket = _guidedDescaleStart;
    if (ticket == null || ticket.dispatched) return;
    ticket.cancel();
    _guidedDescaleStart = null;
  }

  void _refuseGuidedDescaleStateRequest(MachineState state) {
    final onlyGuided = guidedDescaleOnlyStates.contains(state);
    if (!onlyGuided && state != MachineState.descaling) return;
    if (_guidedDescaleReported) throw GuidedDescaleRequiredException(state);
    if (onlyGuided) throw const GuidedDescaleUnsupportedException();
  }

  _GuidedDescaleSession _requireGuidedDescaleSession() {
    if (!_guidedDescaleSupportedNow) {
      throw const GuidedDescaleUnsupportedException();
    }
    return _guidedDescaleSession!;
  }

  void _restoreLostGuidedDescaleFlag(int stateByte, int substateByte) {
    final lost =
        substateByte == 0 &&
        isGuidedDescaleState(De1StateEnum.fromHexValue(stateByte));
    if (lost == _guidedDescaleAppFlagLost) return;
    _guidedDescaleAppFlagLost = lost;
    if (!lost || !_guidedDescaleSupportedNow) return;
    unawaited(
      _writeGuidedDescaleAppFlags(_guidedDescaleSession!)
          .catchError((Object error, StackTrace stackTrace) {
            _log.warning(
              'Could not write the guided descale app flag again: $error',
              error,
              stackTrace,
            );
          }),
    );
  }

  Future<void> _writeGuidedDescaleAppFlags(_GuidedDescaleSession session) =>
      _writeAppFeatureFlagsBound(
        session.owner,
        session.generation,
        session.epoch,
        session.appFlags,
      );

  Future<GuidedDescaleStatus> _readGuidedDescaleStatus() async {
    final session = _requireGuidedDescaleSession();
    final frame = await _mmrReadRaw(
      BengleMmr.descaleStatus.address,
      length: BengleMmr.descaleStatus.length ~/ 4 - 1,
      label: BengleMmr.descaleStatus.name,
      timeout: _guidedDescaleReadTimeout,
      retries: 0,
      retryOnTimeout: false,
    );
    if (!_guidedDescaleSessionCurrent(session)) {
      throw const GuidedDescaleSessionChangedException();
    }
    return GuidedDescaleStatus.decode(frame.skip(4).toList());
  }

  Future<GuidedDescaleRecord> _readGuidedDescaleRecord() async {
    final session = _requireGuidedDescaleSession();
    const item = BengleMmr.descaleRecord;
    final secondAddress = item.address + 16;
    final frames = await _firmwareMmrGate.runMmr(() async {
      final second = _mmr
          .map((data) => data.buffer.asUint8List().toList())
          .firstWhere((frame) => _mmrFrameAddress(frame) == secondAddress)
          .timeout(
            _guidedDescaleReadTimeout,
            onTimeout: () =>
                throw MmrTimeoutException(item.name, _guidedDescaleReadTimeout),
          );
      second.ignore();
      final first = await _mmrReadRawPermitted(
        item.address,
        length: item.length ~/ 4 - 1,
        label: item.name,
        timeout: _guidedDescaleReadTimeout,
        retries: 0,
        retryOnTimeout: false,
      );
      return [first, await second];
    });
    if (!_guidedDescaleSessionCurrent(session)) {
      throw const GuidedDescaleSessionChangedException();
    }
    return GuidedDescaleRecord.decode([
      for (final frame in frames) ...frame.skip(4),
    ]);
  }

  int _mmrFrameAddress(List<int> frame) =>
      frame.length < 4 ? -1 : (frame[1] << 16) | (frame[2] << 8) | frame[3];

  Future<void> _sendGuidedDescaleCommand({
    required int action,
    required int promptNumber,
  }) async {
    _requireGuidedDescaleSession();
    await _mmrWriteRaw(
      BengleMmr.descaleCommand.address,
      [action, promptNumber, 0, 0],
      label: BengleMmr.descaleCommand.name,
      retryOnTimeout: false,
    );
  }

  GuidedDescaleStartTicket _beginGuidedDescaleStart(GuidedDescalePhase phase) {
    _requireGuidedDescaleSession();
    if (_guidedDescaleStart?.isCancelled == false) {
      throw const GuidedDescaleStartPendingException();
    }
    _requireGuidedDescaleStartState(phase);
    final ticket = GuidedDescaleStartTicket(phase);
    _guidedDescaleStart = ticket;
    return ticket;
  }

  void _requireGuidedDescaleStartState(GuidedDescalePhase phase) {
    final state = latestMachineState;
    if (state == null || !phase.permittedStates.contains(state)) {
      throw GuidedDescaleStateConflictException(phase, state);
    }
  }

  void _verifyGuidedDescaleStart(
    GuidedDescaleStartTicket ticket,
    _GuidedDescaleSession? session,
  ) {
    if (ticket.isCancelled ||
        !identical(ticket, _guidedDescaleStart) ||
        !_guidedDescaleSessionCurrent(session)) {
      throw const GuidedDescaleStartCancelledException();
    }
    _requireGuidedDescaleStartState(ticket.phase);
  }

  Future<void> _dispatchGuidedDescaleStart(
    GuidedDescaleStartTicket ticket,
  ) async {
    final session = _guidedDescaleSession;
    try {
      _verifyGuidedDescaleStart(ticket, session);
      try {
        await _writeGuidedDescaleAppFlags(session!);
      } on PistonPurgeSessionChangedException {
        throw const GuidedDescaleStartCancelledException();
      }
      await _transport.writeWithResponse(
        Endpoint.requestedState,
        Uint8List.fromList([_guidedDescaleRequest(ticket.phase).hexValue]),
        retryOnTimeout: false,
        beforeDispatch: () {
          _verifyGuidedDescaleStart(ticket, session);
          ticket.markDispatched();
        },
      );
    } finally {
      if (identical(_guidedDescaleStart, ticket)) _guidedDescaleStart = null;
    }
  }

  De1StateEnum _guidedDescaleRequest(GuidedDescalePhase phase) =>
      switch (phase) {
        GuidedDescalePhase.cooldown => De1StateEnum.cooldown,
        GuidedDescalePhase.acid => De1StateEnum.descale,
        GuidedDescalePhase.rinse => De1StateEnum.waterPathRinse,
      };
}

mixin GuidedDescaleDevice on UnifiedDe1 implements GuidedDescaleCapability {
  @override
  bool get guidedDescaleSupported => _guidedDescaleSupportedNow;

  @override
  bool get guidedDescaleReported => _guidedDescaleReported;

  @override
  Future<GuidedDescaleStatus> readGuidedDescaleStatus() =>
      _readGuidedDescaleStatus();

  @override
  Future<GuidedDescaleRecord> readGuidedDescaleRecord() =>
      _readGuidedDescaleRecord();

  @override
  GuidedDescaleStartTicket beginGuidedDescaleStart(GuidedDescalePhase phase) =>
      _beginGuidedDescaleStart(phase);

  @override
  Future<void> dispatchGuidedDescaleStart(GuidedDescaleStartTicket ticket) =>
      _dispatchGuidedDescaleStart(ticket);

  @override
  Future<void> sendGuidedDescaleCommand({
    required int action,
    required int promptNumber,
  }) => _sendGuidedDescaleCommand(action: action, promptNumber: promptNumber);
}
