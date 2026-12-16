import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/services/serial/serial_writer.dart';

Uint8List _line(String command) => utf8.encode('$command\n');

void main() {
  late Completer<void> gate;
  late List<String> port;
  late SerialWriter writer;

  setUp(() {
    gate = Completer<void>();
    port = [];
    writer = SerialWriter.withSink((bytes) async {
      await gate.future;
      port.add(utf8.decode(bytes).trimRight());
    });
  });

  tearDown(() async {
    if (!gate.isCompleted) gate.complete();
    await writer.close();
  });

  Matcher queueFull() => throwsA(
    isA<StateError>().having(
      (e) => e.message,
      'message',
      'Serial write queue is full',
    ),
  );

  test('with 32 writes pending a stop write is accepted in FIFO order and '
      'a non-stop write is refused', () async {
    final writes = [for (var i = 0; i < 32; i++) writer.write(_line('<+$i>'))];

    await expectLater(writer.write(_line('<B>04')), queueFull());
    final idle = writer.write(_line('<B>02'));
    final sleep = writer.write(_line('<B>00'));
    await expectLater(writer.write(_line('<I>00')), queueFull());

    gate.complete();
    await Future.wait([...writes, idle, sleep]);

    expect(port, [for (var i = 0; i < 32; i++) '<+$i>', '<B>02', '<B>00']);
  });

  test(
    'a stop write is accepted when the pending bytes are at the cap',
    () async {
      final big = writer.write(Uint8List(65536));

      await expectLater(writer.write(_line('<+M>')), queueFull());
      final idle = writer.write(_line('<B>02'));

      gate.complete();
      await big;
      await idle;

      expect(port.last, '<B>02');
    },
  );

  test('a requestedState write that is not a stop keeps the cap', () async {
    final writes = [for (var i = 0; i < 32; i++) writer.write(_line('<+$i>'))];

    for (final command in ['<B>15', '<B>16', '<B>17', '<B>']) {
      await expectLater(writer.write(_line(command)), queueFull());
    }

    gate.complete();
    await Future.wait(writes);
  });
}
