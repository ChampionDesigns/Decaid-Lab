import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/de1_rawmessage.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';

De1RawMessage _raw(
  String payload, {
  De1RawOperationType operation = De1RawOperationType.write,
  String? uuid,
}) => De1RawMessage(
  type: De1RawMessageType.request,
  operation: operation,
  characteristicUUID: uuid ?? Endpoint.requestedState.uuid,
  payload: payload,
);

void main() {
  test('a requested-state write whose first byte is idle requests idle', () {
    expect(_raw('02').requestsIdle, isTrue);
    expect(_raw('0200').requestsIdle, isTrue);
  });

  test('other payloads do not request idle', () {
    for (final payload in ['00', '04', '17', '0x02', '2', '', 'zz']) {
      expect(_raw(payload).requestsIdle, isFalse, reason: payload);
    }
  });

  test('a read or another characteristic does not request idle', () {
    expect(
      _raw('02', operation: De1RawOperationType.read).requestsIdle,
      isFalse,
    );
    expect(_raw('02', uuid: Endpoint.shotSettings.uuid).requestsIdle, isFalse);
  });
}
