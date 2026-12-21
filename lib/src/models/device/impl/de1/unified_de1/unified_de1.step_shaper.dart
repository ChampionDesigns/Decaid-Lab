part of 'unified_de1.dart';

class StepShaperReadTimings {
  const StepShaperReadTimings({
    this.firstReadDelay = const Duration(seconds: 1),
    this.retryDelay = const Duration(seconds: 5),
    this.requestTimeout = const Duration(seconds: 1),
  });

  final Duration firstReadDelay;
  final Duration retryDelay;
  final Duration requestTimeout;
}

const _stepShaperHalfLength = 16;
const _stepShaperLenByte = 3;
const _stepShaperMaxPasses = 3;
const _stepShaperShotReads = 2;
const _espressoStateByte = 0x04;

extension UnifiedDe1StepShaper on UnifiedDe1 {
  void _watchShotStateForStepShaper() {
    _stepShaperStateSubscription?.cancel();
    _lastStateByteSeen = null;
    _lastSeenLatchCount = null;
    _stepShaperLink++;
    _stepShaperUnanswered = false;
    _stepShaperStateSubscription = _transport.state.listen(
      _onStateForStepShaper,
      onError: (Object _) {},
    );
  }

  void _stopStepShaperWatch() {
    _stepShaperStateSubscription?.cancel();
    _stepShaperStateSubscription = null;
    _lastStateByteSeen = null;
    _lastSeenLatchCount = null;
    _stepShaperShotRunning = false;
    _stepShaperEpoch++;
  }

  void _onStateForStepShaper(ByteData data) {
    if (data.lengthInBytes == 0) return;
    final state = data.getUint8(0);
    final previous = _lastStateByteSeen;
    _lastStateByteSeen = state;
    final espresso = state == _espressoStateByte;
    if (!espresso) {
      _stepShaperShotRunning = false;
      return;
    }
    if (previous == _espressoStateByte || !isBengle) return;
    _stepShaperShotRunning = true;
    _stepShaperReport = null;
    final epoch = ++_stepShaperEpoch;
    unawaited(_readShotStepShaper(epoch, _lastSeenLatchCount));
  }

  bool _isCurrentStepShaperRead(int epoch) => epoch == _stepShaperEpoch;

  Future<void> _readShotStepShaper(int epoch, int? baseline) async {
    final timings = stepShaperReadTimings;
    for (var read = 0; read < _stepShaperShotReads; read++) {
      await Future<void>.delayed(
        read == 0 ? timings.firstReadDelay : timings.retryDelay,
      );
      if (!_isCurrentStepShaperRead(epoch) ||
          !_stepShaperShotRunning ||
          _stepShaperUnanswered) {
        return;
      }
      final report = await _queuedStepShaperRead();
      if (!_isCurrentStepShaperRead(epoch) || report == null) continue;
      if (baseline == null) {
        _log.info(
          'Step Shaper report accepted with no baseline latch count '
          '(latch ${report.latchCount})',
        );
        _stepShaperReport = report;
        return;
      }
      if (report.latchCount != baseline) {
        _stepShaperReport = report;
        return;
      }
      _log.info(
        'Step Shaper latch count ${report.latchCount} equals the '
        'baseline; the machine did not latch for this shot yet',
      );
    }
  }

  Future<StepShaperReport?> _queuedStepShaperRead() {
    final read = _profileUploadQueue.then((_) => _readStepShaperLatched());
    _profileUploadQueue = read.then<void>((_) {}, onError: (Object _) {});
    return read;
  }

  Future<StepShaperReport?> _readStepShaperLatched() async {
    if (_stepShaperUnanswered) return null;
    final timeout = stepShaperReadTimings.requestTimeout;
    try {
      for (var pass = 0; pass < _stepShaperMaxPasses; pass++) {
        final head = await _readStepShaperHalf(0, timeout);
        final tail = await _readStepShaperHalf(_stepShaperHalfLength, timeout);
        final check = await _readStepShaperHalf(0, timeout);
        if (head[2] == check[2]) {
          _lastSeenLatchCount = head[2];
          return StepShaperReport.fromBytes([...head, ...tail]);
        }
      }
      _log.warning(
        'Step Shaper report read failed: the latch count changed on '
        'each of $_stepShaperMaxPasses passes',
      );
    } catch (e) {
      _log.warning('Step Shaper report read failed: $e');
    }
    return null;
  }

  void _readStepShaperAtConnect() {
    final read = _profileUploadQueue.then(
      (_) => _readStepShaperBaseline(stepShaperReadTimings.requestTimeout),
    );
    _profileUploadQueue = read.catchError((Object _) {});
  }

  Future<void> _readStepShaperAfterUpload(Duration timeout) =>
      _stepShaperShotRunning
      ? _readStepShaperRelatch()
      : _readStepShaperBaseline(timeout);

  Future<void> _readStepShaperRelatch() async {
    final countBefore = _lastSeenLatchCount;
    final epoch = _stepShaperEpoch;
    final report = await _readStepShaperLatched();
    if (report == null ||
        !_stepShaperShotRunning ||
        !_isCurrentStepShaperRead(epoch)) {
      return;
    }
    final known = _stepShaperReport?.latchCount ?? countBefore;
    if (known == null || known == report.latchCount) return;
    _log.info(
      'Step Shaper re-latched after a profile upload during the shot '
      '(latch $known to ${report.latchCount})',
    );
    _stepShaperReport = report;
  }

  Future<void> _readStepShaperBaseline(Duration timeout) async {
    if (_stepShaperUnanswered) return;
    try {
      final head = await _readStepShaperHalf(
        0,
        timeout,
      ).timeout(timeout, onTimeout: () => const <int>[]);
      if (head.length == _stepShaperHalfLength) _lastSeenLatchCount = head[2];
    } catch (e) {
      _log.fine('Step Shaper baseline read failed: $e');
    }
  }

  Future<List<int>> _readStepShaperHalf(int offset, Duration timeout) async {
    final link = _stepShaperLink;
    final List<int> reply;
    try {
      reply = await _mmrReadRaw(
        MMRItem.nativeShapeLatched.address + offset,
        length: _stepShaperLenByte,
        label: '${MMRItem.nativeShapeLatched.name}+$offset',
        timeout: timeout,
        retries: 0,
        bound: _MmrReadBound.afterAdmission,
        admissionCeiling: timeout,
      );
    } on _MmrNotSentException {
      rethrow;
    } on MmrTimeoutException {
      _markStepShaperUnanswered(link);
      rethrow;
    }
    if (reply.length < 4 + _stepShaperHalfLength) {
      throw FormatException(
        'Step Shaper reply has ${reply.length} bytes, needs '
        '${4 + _stepShaperHalfLength}',
      );
    }
    return reply.sublist(4, 4 + _stepShaperHalfLength);
  }

  void _forgetStepShaperDefaults() {
    _stepShaperDefaultsEpoch++;
    _stepShaperDefaults = null;
    _stepShaperDefaultsRead = null;
  }

  Future<StepShaperDefaults> _queuedStepShaperDefaultsRead() {
    final epoch = _stepShaperDefaultsEpoch;
    final read = _profileUploadQueue.then((_) => _readCurveShaperDefaults());
    _profileUploadQueue = read.then<void>((_) {}, onError: (Object _) {});
    return read
        .then((defaults) {
          if (epoch == _stepShaperDefaultsEpoch) {
            _stepShaperDefaults = defaults;
          }
          return defaults;
        })
        .whenComplete(() {
          if (epoch == _stepShaperDefaultsEpoch) {
            _stepShaperDefaultsRead = null;
          }
        });
  }

  Future<StepShaperDefaults> _readCurveShaperDefaults() async {
    final timeout = stepShaperReadTimings.requestTimeout;
    final head = await _readCurveShaperDefaultsHalf(0, timeout);
    if (head[0] != StepShaper.version) {
      return const StepShaperDefaults.unsupported();
    }
    final tail = await _readCurveShaperDefaultsHalf(
      _stepShaperHalfLength,
      timeout,
    );
    final tailLength =
        MMRItem.curveShaperDefaults.length - _stepShaperHalfLength;
    return StepShaperDefaults.fromRow([...head, ...tail.take(tailLength)]);
  }

  Future<List<int>> _readCurveShaperDefaultsHalf(
    int offset,
    Duration timeout,
  ) async {
    final reply = await _mmrReadRaw(
      MMRItem.curveShaperDefaults.address + offset,
      length: _stepShaperLenByte,
      label: '${MMRItem.curveShaperDefaults.name}+$offset',
      timeout: timeout,
      retries: 0,
      bound: _MmrReadBound.fromRequest,
    );
    if (reply.length < 4 + _stepShaperHalfLength) {
      throw FormatException(
        'CurveShaperDefaults reply has ${reply.length} bytes, needs '
        '${4 + _stepShaperHalfLength}',
      );
    }
    return reply.sublist(4, 4 + _stepShaperHalfLength);
  }

  void _markStepShaperUnanswered(int link) {
    if (link != _stepShaperLink || _stepShaperUnanswered) return;
    _stepShaperUnanswered = true;
    _log.info(
      'Step Shaper reg 66 did not answer; no more reg 66 reads until the '
      'next connect',
    );
  }
}
