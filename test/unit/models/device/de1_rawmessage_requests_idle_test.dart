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
  test('a requested-state write whose first byte is idle or sleep is a '
      'stop', () {
    for (final payload in ['02', '0200', '00', '0002']) {
      expect(_raw(payload).requestsStop, isTrue, reason: payload);
    }
  });

  test('other payloads are not a stop', () {
    for (final payload in ['04', '17', '15', '0x02', '2', '', 'zz']) {
      expect(_raw(payload).requestsStop, isFalse, reason: payload);
    }
  });

  test('a payload that does not decode is not a stop', () {
    for (final payload in ['02f', '00f', '+2', '-0', ' 2', '2 ', '0g']) {
      expect(_raw(payload).requestsStop, isFalse, reason: payload);
    }
  });

  test('a read or another characteristic is not a stop', () {
    expect(
      _raw('02', operation: De1RawOperationType.read).requestsStop,
      isFalse,
    );
    expect(_raw('02', uuid: Endpoint.shotSettings.uuid).requestsStop, isFalse);
    expect(_raw('00', uuid: Endpoint.shotSettings.uuid).requestsStop, isFalse);
  });

  test('decodeRawHexPayload decodes only whole pairs of hex digits', () {
    expect(decodeRawHexPayload('0aFF'), [0x0a, 0xff]);
    expect(decodeRawHexPayload(''), isEmpty);
    for (final payload in ['02f', '+2', '-1', ' 2', '0x', 'zz']) {
      expect(decodeRawHexPayload(payload), isNull, reason: payload);
    }
  });
}
