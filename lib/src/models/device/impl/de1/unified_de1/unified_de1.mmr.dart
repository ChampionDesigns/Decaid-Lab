part of 'unified_de1.dart';

const _mmrReadTimeout = Duration(seconds: 4);

const _mmrReadRetries = 2;

const _mmrReadRetrySettle = Duration(milliseconds: 300);

enum _MmrReadBound { none, afterAdmission, fromRequest }

extension UnifiedDe1MMR on UnifiedDe1 {
  Future<List<int>> _mmrRead(
    MMRItem item, {
    int length = 0,
    Duration? timeout,
    int? retries,
    Duration? retrySettle,
  }) => _mmrReadRaw(
    item.address,
    length: length,
    label: item.name,
    timeout: timeout,
    retries: retries,
    retrySettle: retrySettle,
  );

  Future<void> _mmrWrite(MMRItem item, List<int> bufferData) =>
      _mmrWriteRaw(item.address, bufferData, label: item.name);

  Future<List<int>> _mmrReadRaw(
    int address, {
    int length = 0,
    String? label,
    Duration? timeout,
    int? retries,
    Duration? retrySettle,
    bool strictResponse = false,
    _MmrReadBound bound = _MmrReadBound.none,
    Duration? admissionCeiling,
    bool retryOnTimeout = true,
    void Function()? beforeDispatch,
    bool Function()? shouldRetryAfterRecovery,
  }) {
    final logLabel = label ?? '0x${address.toRadixString(16)}';
    final explicitTimeout = timeout;
    if (explicitTimeout == null ||
        !(strictResponse || bound != _MmrReadBound.none)) {
      return _firmwareMmrGate.runMmr(
        () => _mmrReadRawPermitted(
          address,
          length: length,
          label: label,
          timeout: timeout,
          retries: retries,
          retrySettle: retrySettle,
          strictResponse: strictResponse,
          retryOnTimeout: retryOnTimeout,
          beforeDispatch: beforeDispatch,
          shouldRetryAfterRecovery: shouldRetryAfterRecovery,
        ),
      );
    }
    return _firmwareMmrGate.runMmrBounded<List<int>>(
      timeout: explicitTimeout,
      admissionTimeout: !strictResponse && bound == _MmrReadBound.afterAdmission
          ? admissionCeiling ?? explicitTimeout
          : null,
      timeoutError: () => strictResponse
          ? MmrTimeoutException(logLabel, explicitTimeout)
          : _MmrNotSentException(logLabel, explicitTimeout),
      operation: (deadline) => _mmrReadRawPermitted(
        address,
        length: length,
        label: label,
        timeout: explicitTimeout,
        retries: retries,
        retrySettle: retrySettle,
        strictResponse: strictResponse,
        retryOnTimeout: retryOnTimeout,
        beforeDispatch: beforeDispatch,
        shouldRetryAfterRecovery: shouldRetryAfterRecovery,
        deadline: deadline,
      ),
    );
  }

  Future<List<int>> _mmrReadRawPermitted(
    int address, {
    int length = 0,
    String? label,
    Duration? timeout,
    int? retries,
    Duration? retrySettle,
    bool strictResponse = false,
    bool retryOnTimeout = true,
    void Function()? beforeDispatch,
    bool Function()? shouldRetryAfterRecovery,
    _MmrReadDeadline? deadline,
  }) async {
    final logLabel = label ?? '0x${address.toRadixString(16)}';
    final readTimeout = timeout ?? _mmrReadTimeout;
    final readRetries = retries ?? _mmrReadRetries;
    final readRetrySettle = retrySettle ?? _mmrReadRetrySettle;
    ByteData bytes = ByteData(20);
    bytes.setInt32(0, address, Endian.big);
    var buffer = bytes.buffer.asUint8List();
    buffer[0] = (length % 0xFF);
    var sent = false;
    MmrTimeoutException timedOut() => strictResponse || sent
        ? MmrTimeoutException(logLabel, readTimeout)
        : _MmrNotSentException(logLabel, readTimeout);

    for (var attempt = 0; ; attempt++) {
      final attemptTimeout = deadline?.remaining;
      if (attemptTimeout != null && attemptTimeout <= Duration.zero) {
        throw timedOut();
      }
      _log.info("mmr read: $logLabel${attempt > 0 ? ' (retry $attempt)' : ''}");
      _log.fine(
        'sending read req ${buffer.map((e) => e.toRadixString(16)).toList()}',
      );

      var dispatched = false;
      var responseConsumed = false;
      var deadlineElapsed = false;
      var dispatchIngressSeq = -1;
      final guardedDispatch = strictResponse || deadline != null;
      final guard =
          guardedDispatch &&
          (strictResponse || _transport.supportsGuardedDispatch);
      Completer<List<int>>? responseCompleter;
      Completer<void>? deadlineCompleter;
      StreamSubscription<(int, ByteData)>? strictSubscription;
      Timer? attemptTimer;
      if (guardedDispatch) {
        responseCompleter = strictResponse ? Completer<List<int>>() : null;
        deadlineCompleter = Completer<void>();
        attemptTimer = Timer(attemptTimeout ?? readTimeout, () {
          deadlineElapsed = true;
          if (!deadlineCompleter!.isCompleted) deadlineCompleter.complete();
          if (responseCompleter != null && !responseCompleter.isCompleted) {
            responseCompleter.complete(<int>[]);
          }
        });
      }
      final Future<List<int>> responseFuture;
      if (strictResponse) {
        strictSubscription = _transport.mmrIngress.listen((event) {
          if (!dispatched || responseConsumed) return;
          final (seq, d) = event;
          if (dispatchIngressSeq < 0 || seq <= dispatchIngressSeq) return;
          final frame = d.buffer.asUint8List().toList();
          if (frame.length >= 4 &&
              _mmrFrameAddress(frame) != (address & 0xFFFFFF)) {
            return;
          }
          responseConsumed = true;
          if (!responseCompleter!.isCompleted) {
            responseCompleter.complete(frame);
          }
        });
        responseFuture = responseCompleter!.future;
      } else {
        responseFuture = _mmr
            .map((d) => d.buffer.asUint8List().toList())
            .firstWhere(
              (element) =>
                  (!guard || dispatched) &&
                  buffer[1] == element[1] &&
                  buffer[2] == element[2] &&
                  buffer[3] == element[3],
              orElse: () => <int>[],
            )
            .timeout(attemptTimeout ?? readTimeout, onTimeout: () => <int>[]);
      }

      try {
        if (guardedDispatch) {
          if (!guard) sent = true;
          final writeFuture = _transport.writeWithResponse(
            Endpoint.readFromMMR,
            Uint8List.fromList(buffer),
            retryOnTimeout: retryOnTimeout,
            beforeDispatch: guard
                ? () {
                    if (deadlineElapsed || (deadline?.isExpired ?? false)) {
                      throw timedOut();
                    }
                    beforeDispatch?.call();
                    dispatchIngressSeq = _transport.mmrIngressSequence;
                    dispatched = true;
                    sent = true;
                  }
                : beforeDispatch,
            shouldRetryAfterRecovery: shouldRetryAfterRecovery,
          );
          final writeCompleted = await Future.any<bool>([
            writeFuture.then((_) => true),
            deadlineCompleter!.future.then((_) => false),
          ]);
          if (!writeCompleted) {
            writeFuture.ignore();
            throw timedOut();
          }
        } else {
          sent = true;
          await _transport.writeWithResponse(
            Endpoint.readFromMMR,
            Uint8List.fromList(buffer),
            retryOnTimeout: retryOnTimeout,
            beforeDispatch: beforeDispatch,
            shouldRetryAfterRecovery: shouldRetryAfterRecovery,
          );
        }

        final result = await responseFuture;
        if (result.isNotEmpty) {
          _log.info(
            "listen event Result:  ${result.map((e) => e.toRadixString(16)).toList()}",
          );
          return result;
        }
      } finally {
        responseConsumed = true;
        attemptTimer?.cancel();
        unawaited(strictSubscription?.cancel());
      }

      if (attempt >= readRetries || (deadline?.isExpired ?? false)) {
        throw MmrTimeoutException(logLabel, readTimeout);
      }
      _log.warning(
        'mmr read $logLabel timed out (attempt ${attempt + 1} of '
        '${readRetries + 1}), retrying',
      );
      if (deadline == null) {
        await Future<void>.delayed(readRetrySettle);
      } else {
        final settle = deadline.remaining < readRetrySettle
            ? deadline.remaining
            : readRetrySettle;
        if (settle <= Duration.zero) {
          throw MmrTimeoutException(logLabel, readTimeout);
        }
        await Future<void>.delayed(settle);
      }
    }
  }

  Future<void> _mmrWriteRaw(
    int address,
    List<int> bufferData, {
    String? label,
    bool retryOnTimeout = true,
    void Function()? beforeDispatch,
    bool Function()? shouldRetryAfterRecovery,
  }) => _firmwareMmrGate.runMmr(
    () => _mmrWriteRawPermitted(
      address,
      bufferData,
      label: label,
      retryOnTimeout: retryOnTimeout,
      beforeDispatch: beforeDispatch,
      shouldRetryAfterRecovery: shouldRetryAfterRecovery,
    ),
  );

  Future<void> _mmrWriteRawPermitted(
    int address,
    List<int> bufferData, {
    String? label,
    bool retryOnTimeout = true,
    void Function()? beforeDispatch,
    bool Function()? shouldRetryAfterRecovery,
  }) async {
    final logLabel = label ?? '0x${address.toRadixString(16)}';
    _log.info("mmr write: $logLabel");

    ByteData bytes = ByteData(20);
    bytes.setInt32(0, address, Endian.big);
    var buffer = bytes.buffer.asUint8List();
    buffer[0] = (bufferData.length % 0xFF);
    var i = 0;
    for (var _ in bufferData) {
      buffer[i + 4] = bufferData[i++];
    }
    _log.fine('payload ${bufferData.map((e) => e.toRadixString(16)).toList()}');
    return _transport.writeWithResponse(
      Endpoint.writeToMMR,
      Uint8List.fromList(buffer),
      retryOnTimeout: retryOnTimeout,
      beforeDispatch: beforeDispatch,
      shouldRetryAfterRecovery: shouldRetryAfterRecovery,
    );
  }

  int _unpackMMRInt(List<int> buffer) {
    if (buffer.length < 20) {
      throw StateError(
        'MMR response buffer too short (got ${buffer.length} bytes, '
        'expected at least 20)',
      );
    }
    ByteData bytes = ByteData(20);
    var i = 0;
    var list = bytes.buffer.asUint8List();
    for (var _ in list) {
      list[i] = buffer[i++];
    }
    return bytes.getInt32(4, Endian.little);
  }

  int _unpackMMRIntAt(List<int> buffer, int wordIndex) {
    final needed = 4 + 4 * (wordIndex + 1);
    if (buffer.length < needed) {
      throw StateError(
        'MMR response buffer too short (got ${buffer.length} bytes, '
        'expected at least $needed for word $wordIndex)',
      );
    }
    ByteData bytes = ByteData(20);
    var list = bytes.buffer.asUint8List();
    final copyable = buffer.length < 20 ? buffer.length : 20;
    for (var i = 0; i < copyable; i++) {
      list[i] = buffer[i];
    }
    return bytes.getInt32(4 + 4 * wordIndex, Endian.little);
  }

  Future<List<int>> _mmrReadWords(
    int startAddress, {
    required int wordCount,
    String? label,
  }) async {
    if (wordCount < 1 || wordCount > 4) {
      throw RangeError.range(wordCount, 1, 4, 'wordCount');
    }
    final result = await _mmrReadRaw(
      startAddress,
      length: wordCount - 1,
      label: label ?? '0x${startAddress.toRadixString(16)}',
    );
    return List<int>.generate(
      wordCount,
      (index) => _unpackMMRIntAt(result, index),
    );
  }

  Uint8List _packMMRInt(int number) {
    var bytes = ByteData(4);
    bytes.setUint32(0, number, Endian.little);
    return bytes.buffer.asUint8List();
  }

  Future<int> _readMMRInt(
    MMRItem item, {
    Duration? timeout,
    int? retries,
    Duration? retrySettle,
  }) async {
    final result = await _mmrRead(
      item,
      timeout: timeout,
      retries: retries,
      retrySettle: retrySettle,
    );
    return _unpackMMRInt(result);
  }

  Future<double> _readMMRScaled(
    MMRItem item, {
    Duration? timeout,
    int? retries,
    Duration? retrySettle,
  }) async {
    final rawValue = await _readMMRInt(
      item,
      timeout: timeout,
      retries: retries,
      retrySettle: retrySettle,
    );
    return rawValue.toDouble() * item.readScale;
  }

  Future<void> _writeMMRInt(MMRItem item, int value) async {
    await _mmrWrite(item, _packMMRInt(_clampToWriteBound(item, value)));
  }

  int _scaledClampedMMRInt(MMRItem item, double value) {
    return _clampToWriteBound(item, (value * item.writeScale).toInt());
  }

  int _clampToWriteBound(MMRItem item, int value) {
    final bound = mmrItemWriteBound(item);
    final min = bound.min;
    final max = bound.max;
    return (min != null && max != null) ? value.clamp(min, max) : value;
  }

  Future<void> _writeMMRScaled(MMRItem item, double value) async {
    await _writeMMRInt(item, _scaledClampedMMRInt(item, value));
  }
}

class _MmrNotSentException extends MmrTimeoutException {
  const _MmrNotSentException(super.mmrItemName, super.timeout);
}
