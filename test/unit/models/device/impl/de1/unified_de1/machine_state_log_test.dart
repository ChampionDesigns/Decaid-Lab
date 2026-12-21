import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';

import '../../../../../../helpers/fake_ble_transport.dart';

final class _RegisterFailTransport extends FakeBleTransport {
  bool failRegisterReads = false;

  @override
  Future<void> write(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    bool withResponse = true,
    Duration? timeout,
  }) async {
    if (failRegisterReads && characteristicUUID == Endpoint.readFromMMR.uuid) {
      throw StateError('register read failed');
    }
    await super.write(
      serviceUUID,
      characteristicUUID,
      data,
      withResponse: withResponse,
      timeout: timeout,
    );
  }
}

void main() {
  late _RegisterFailTransport transport;
  late UnifiedDe1 de1;
  late List<LogRecord> records;

  List<String> stateLines() => [
    for (final r in records)
      if (r.message.startsWith('Machine state:')) r.message,
  ];

  void emitState(De1StateEnum state, int rawSubstate) => transport
      .emitNotification(Endpoint.stateInfo, [state.hexValue, rawSubstate]);

  Future<void> connect({List<int> stateAtConnect = const [0x2, 0x0]}) async {
    transport.queueRead(
      Endpoint.stateInfo.uuid,
      Uint8List.fromList(stateAtConnect),
    );
    transport.queueOnConnectResponses();
    await de1.onConnect();
    await pumpEventQueue();
  }

  setUp(() {
    records = [];
    final previousLevel = Logger.root.level;
    Logger.root.level = Level.ALL;
    addTearDown(() => Logger.root.level = previousLevel);
    final subscription = Logger.root.onRecord.listen(records.add);
    addTearDown(subscription.cancel);
    transport = _RegisterFailTransport();
    addTearDown(transport.dispose);
    de1 = UnifiedDe1(transport: transport);
  });

  test('a connect writes the state at connect', () async {
    await connect(stateAtConnect: [De1StateEnum.idle.hexValue, 0x0]);

    expect(stateLines(), ['Machine state: idle / idle (0)']);
    final record = records.singleWhere(
      (r) => r.message.startsWith('Machine state:'),
    );
    expect(record.loggerName, 'DE1');
    expect(record.level, Level.INFO);
  });

  test('a change of state or substate writes one line', () async {
    await connect();
    records.clear();

    emitState(De1StateEnum.espresso, De1SubState.preInfuse.hexValue);
    emitState(De1StateEnum.espresso, De1SubState.pour.hexValue);
    await pumpEventQueue();

    expect(stateLines(), [
      'Machine state: espresso / preinfusion (4)',
      'Machine state: espresso / pouring (5)',
    ]);
  });

  test('a repeat of the same state and substate writes no line', () async {
    await connect();
    emitState(De1StateEnum.espresso, De1SubState.pour.hexValue);
    await pumpEventQueue();
    records.clear();

    emitState(De1StateEnum.espresso, De1SubState.pour.hexValue);
    emitState(De1StateEnum.espresso, De1SubState.pour.hexValue);
    await pumpEventQueue();

    expect(stateLines(), isEmpty);
  });

  test('an error substate writes its name and number', () async {
    await connect();
    records.clear();

    emitState(De1StateEnum.fatalError, 221);
    await pumpEventQueue();

    expect(stateLines(), ['Machine state: error / errorPumpFault (221)']);
  });

  test('an unknown substate writes its raw number', () async {
    await connect();
    records.clear();

    emitState(De1StateEnum.idle, 0x7B);
    await pumpEventQueue();

    expect(stateLines(), ['Machine state: idle / unknown (123)']);
  });

  test('an unknown state writes its raw number', () async {
    await connect();
    records.clear();

    transport.emitNotification(Endpoint.stateInfo, [0x7F, 0x0]);
    await pumpEventQueue();

    expect(stateLines(), ['Machine state: unknown(127) / idle (0)']);
  });

  test('a failed connect stops the state log', () async {
    transport.queueRead(
      Endpoint.stateInfo.uuid,
      Uint8List.fromList([De1StateEnum.idle.hexValue, 0x0]),
    );
    transport.failRegisterReads = true;
    await expectLater(de1.onConnect(), throwsA(isA<StateError>()));
    records.clear();

    emitState(De1StateEnum.espresso, De1SubState.pour.hexValue);
    await pumpEventQueue();

    expect(stateLines(), isEmpty);
  });

  test('a substate that maps to the same name as the last one still writes '
      'its new number', () async {
    await connect();
    emitState(De1StateEnum.clean, De1SubState.cleanFillGroup.hexValue);
    await pumpEventQueue();
    records.clear();

    emitState(De1StateEnum.clean, De1SubState.cleanGroup.hexValue);
    await pumpEventQueue();

    expect(stateLines(), [
      'Machine state: cleaning / cleaningGroup '
          '(${De1SubState.cleanGroup.hexValue})',
    ]);
  });

  test('a register read writes no state line', () async {
    await connect();
    records.clear();

    transport.emitNotification(Endpoint.readFromMMR, List.filled(20, 0));
    await pumpEventQueue();

    expect(stateLines(), isEmpty);
  });

  test('a reconnect writes the state again', () async {
    await connect(stateAtConnect: [De1StateEnum.idle.hexValue, 0x0]);
    await de1.disconnect();
    records.clear();

    await connect(stateAtConnect: [De1StateEnum.idle.hexValue, 0x0]);

    expect(stateLines(), ['Machine state: idle / idle (0)']);
  });
}
