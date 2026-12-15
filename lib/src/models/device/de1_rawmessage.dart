import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';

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

extension De1RawStateRequest on De1RawMessage {
  bool get requestsIdle =>
      operation == De1RawOperationType.write &&
      Endpoint.fromUuid(characteristicUUID) == Endpoint.requestedState &&
      payload.length >= 2 &&
      int.tryParse(payload.substring(0, 2), radix: 16) ==
          De1StateEnum.idle.hexValue;
}
