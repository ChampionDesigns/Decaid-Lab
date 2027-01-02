import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/device.dart';
import 'package:reaprime/src/models/device/device_identity.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/pending_stops.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/transport/serial_port.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:rxdart/rxdart.dart';

const _idleCommand = '<B>02';
const _espressoCommand = '<B>04';

final class _UsbMachine extends SerialTransport
    implements GuardedSerialTransport, CanonicalDeviceIdentity {
  _UsbMachine({
    required this.state,
    this.id = 'usb-1',
    this.canonicalDeviceId,
    this.answersSubscribe = true,
  });

  String state;
  final bool answersSubscribe;
  final writes = <String>[];
  final _link = BehaviorSubject.seeded(ConnectionState.connected);
  final _input = StreamController<String>.broadcast(sync: true);

  @override
  final String id;

  @override
  String? canonicalDeviceId;

  List<String> get requestedStates => [
    for (final command in writes)
      if (command.startsWith('<B>') && command != '<B>0d') command,
  ];

  void unplug() {
    canonicalDeviceId = null;
    _link.add(ConnectionState.disconnected);
  }

  @override
  String get name => 'USB machine';

  @override
  Stream<ConnectionState> get connectionState => _link.stream;

  @override
  Stream<String> get readStream => _input.stream;

  @override
  Stream<Uint8List> get rawStream => const Stream.empty();

  @override
  Future<void> connect() async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> dispose() async {
    await _link.close();
    await _input.close();
  }

  @override
  Future<void> writeCommand(String command) async {
    writes.add(command);
    final reportsState =
        command.startsWith('<B>') || (command == '<+N>' && answersSubscribe);
    if (reportsState) _input.add('[N]$state\n');
    _answerMmrRead(command);
  }

  void _answerMmrRead(String command) {
    if (!command.startsWith('<E>')) return;
    final address = command.substring(5, 11);
    _input.add('[E]04$address${'0' * 32}\n');
  }

  @override
  Future<void> writeCommandGuarded(
    String command, {
    required void Function() beforeDispatch,
  }) async {
    beforeDispatch();
    await writeCommand(command);
  }

  @override
  Future<void> writeHexCommand(Uint8List command) async {}
}

void main() {
  const pouring = '0405';
  const idle = '0200';
  const sleeping = '0000';

  late PendingStops pendingStops;
  setUp(() => pendingStops = PendingStops());

  Future<UnifiedDe1> connect(_UsbMachine usb) async {
    addTearDown(usb.dispose);
    final de1 = UnifiedDe1(transport: usb, pendingStops: pendingStops);
    await de1.onConnect();
    await pumpEventQueue();
    return de1;
  }

  Future<void> losesRequest(UnifiedDe1 de1, MachineState state) => expectLater(
    de1.requestState(state),
    throwsA(isA<DeviceNotConnectedException>()),
  );

  test('a connect in a drink sends no idle', () async {
    final usb = _UsbMachine(state: pouring);
    final de1 = await connect(usb);

    expect(usb.requestedStates, isEmpty);
    expect(de1.latestMachineState, MachineState.espresso);
  });

  test('a connect to a sleeping machine leaves it asleep', () async {
    final usb = _UsbMachine(state: sleeping);
    final de1 = await connect(usb);

    expect(usb.requestedStates, isEmpty);
    expect(de1.latestMachineState, MachineState.sleeping);
  });

  test('a machine that does not answer the subscribe still reports its state '
      'at the connect', () async {
    final usb = _UsbMachine(state: pouring, answersSubscribe: false);
    final de1 = await connect(usb);

    expect(usb.requestedStates, isEmpty);
    expect(de1.latestMachineState, MachineState.espresso);
  });

  test('a connect after a lost stop sends one idle', () async {
    final first = _UsbMachine(state: pouring);
    final lost = await connect(first);
    first.unplug();
    await losesRequest(lost, MachineState.idle);

    final second = _UsbMachine(state: pouring);
    await connect(second);
    expect(second.requestedStates, [_idleCommand]);

    second.unplug();
    final third = _UsbMachine(state: idle);
    await connect(third);
    expect(third.requestedStates, isEmpty);
  });

  test('a lost stop follows a machine whose session id changes at each '
      'attach', () async {
    final first = _UsbMachine(
      state: pouring,
      id: 'usb-session-1',
      canonicalDeviceId: 'usb-serial-7',
    );
    final lost = await connect(first);
    first.unplug();
    await losesRequest(lost, MachineState.idle);

    final other = _UsbMachine(
      state: pouring,
      id: 'usb-session-2',
      canonicalDeviceId: 'usb-serial-8',
    );
    await connect(other);
    expect(other.requestedStates, isEmpty);

    final second = _UsbMachine(
      state: pouring,
      id: 'usb-session-3',
      canonicalDeviceId: 'usb-serial-7',
    );
    await connect(second);
    expect(second.requestedStates, [_idleCommand]);
  });

  test('a start after the lost stop drops the idle', () async {
    final first = _UsbMachine(state: pouring);
    final lost = await connect(first);
    first.unplug();
    await losesRequest(lost, MachineState.idle);
    await losesRequest(lost, MachineState.espresso);

    final second = _UsbMachine(state: idle);
    await connect(second);

    expect(second.requestedStates, isNot(contains(_idleCommand)));
    expect(second.requestedStates, isNot(contains(_espressoCommand)));
  });
}
