import 'dart:typed_data';

import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/requested_state_write.dart';

final class De1RawMessage {
  final De1RawMessageType type;
  final De1RawOperationType operation;
  final String characteristicUUID;
  final String payload;

  De1RawMessage({
    required this.type,
    required this.operation,
    required this.characteristicUUID,
    required this.payload,
  });

  factory De1RawMessage.fromJson(Map<String, dynamic> json) {
    return De1RawMessage(
      type: De1RawMessageType.values.byName(json['type'] as String),
      operation: De1RawOperationType.values.byName(json['operation'] as String),
      characteristicUUID: json['characteristicUUID'] as String,
      payload: json['payload'] as String,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'type': type.name,
      'operation': operation.name,
      'characteristicUUID': characteristicUUID,
      'payload': payload,
    };
  }
}

enum De1RawMessageType { request, response }

enum De1RawOperationType { read, write, notify }

final _rawHexPayload = RegExp(r'^(?:[0-9a-fA-F]{2})*$');

Uint8List? decodeRawHexPayload(String hex) {
  if (!_rawHexPayload.hasMatch(hex)) return null;
  return Uint8List.fromList([
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ]);
}

extension De1RawStateRequest on De1RawMessage {
  bool get requestsStop {
    if (operation != De1RawOperationType.write) return false;
    final endpoint = Endpoint.fromUuid(characteristicUUID);
    if (endpoint == null) return false;
    final bytes = decodeRawHexPayload(payload);
    return bytes != null && isStopStateWrite(endpoint, bytes);
  }
}
