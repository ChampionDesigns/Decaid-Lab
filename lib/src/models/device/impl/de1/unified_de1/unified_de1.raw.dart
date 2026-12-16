part of 'unified_de1.dart';

extension UnifiedDe1Raw on UnifiedDe1 {
  void initRawStream() {
    if (_rawStreamInitialized) return;
    _rawStreamInitialized = true;
    _rawInputController.stream.listen((input) async {
      final (data, ticket) = input;
      if (data.operation == De1RawOperationType.notify) {
        _log.fine("Ignoring ${data.operation.name}");
        return;
      }
      var endpoint = Endpoint.fromUuid(data.characteristicUUID);
      if (endpoint == null) {
        _log.info("Ignoring unknown endpoint: ${data.characteristicUUID}");
        return;
      }
      try {
        switch (data.operation) {
          case De1RawOperationType.read:
            var response = await _transport.read(endpoint);
            _rawMessageController.add(
              packToRaw(
                data.operation,
                data.characteristicUUID,
                response.buffer.asUint8List(),
              ),
            );
          case De1RawOperationType.write:
            var payload = _hexToBytes(data.payload);
            final profileWrite = _isProfileEndpoint(endpoint);
            if (profileWrite) _forgetUploadedProfile();
            try {
              await _transport.writeWithResponse(
                endpoint,
                payload,
                ticket: ticket,
              );
            } finally {
              if (profileWrite) _forgetUploadedProfile();
            }
            _rawMessageController.add(
              packToRaw(data.operation, data.characteristicUUID, payload),
            );
          case De1RawOperationType.notify:
        }
      } catch (e, st) {
        _log.severe("Failed to process raw: $e", e, st);
      }
    });
  }

  StateWriteTicket? _admitRawStateWrite(De1RawMessage message) {
    if (message.operation != De1RawOperationType.write) return null;
    final endpoint = Endpoint.fromUuid(message.characteristicUUID);
    if (endpoint != Endpoint.requestedState) return null;
    final Uint8List payload;
    try {
      payload = _hexToBytes(message.payload);
    } on FormatException {
      return null;
    } on RangeError {
      return null;
    }
    return _transport.admitStateWrite(Endpoint.requestedState, payload);
  }

  bool _isProfileEndpoint(Endpoint endpoint) =>
      endpoint == Endpoint.headerWrite || endpoint == Endpoint.frameWrite;

  void _forgetUploadedProfile() {
    _rawProfileWrites++;
    _currentProfile = null;
    _lastTailDe1Emulation = false;
  }

  void notifyFrom(Endpoint e, Uint8List data) {
    if (_rawMessageController.isClosed || !_rawMessageController.hasListener) {
      return;
    }
    _rawMessageController.add(
      packToRaw(De1RawOperationType.notify, e.uuid, data),
    );
  }

  De1RawMessage packToRaw(
    De1RawOperationType operation,
    String characteristicUUID,
    Uint8List data,
  ) {
    return De1RawMessage(
      type: De1RawMessageType.response,
      operation: operation,
      characteristicUUID: characteristicUUID,
      payload: data
          .map((byte) => byte.toRadixString(16).padLeft(2, '0').toUpperCase())
          .join(),
    );
  }

  Uint8List _hexToBytes(String hex) {
    final length = hex.length;
    final bytes = Uint8List(length ~/ 2);
    for (int i = 0; i < length; i += 2) {
      bytes[i ~/ 2] = int.parse(hex.substring(i, i + 2), radix: 16);
    }
    return bytes;
  }
}
