import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1_transport.dart';

import '../../../../../../helpers/fake_serial_transport.dart';
import '../../../../../../helpers/ownership_serial_transport.dart';

const _connectSubscriptions = [
  '<+N>',
  '<+M>',
  '<+Q>',
  '<+K>',
  '<+E>',
  '<+I>',
  '<+R>',
  '<+T>',
];
const _bengleSubscriptions = [..._connectSubscriptions, '<+S>', '<-M>'];

int _keepalives(FakeSerialTransport serial) =>
    serial.writes.where((w) => w == '<+N>').length;

void main() {
  group('serial keepalive', () {
    test('sends <+N> every 5 s while connected', () {
      fakeAsync((async) {
        final serial = OwnershipSerialTransport();
        final transport = UnifiedDe1Transport(transport: serial);
        transport.connect();
        async.flushMicrotasks();
        serial.writes.clear();

        async.elapse(const Duration(milliseconds: 4900));
        expect(_keepalives(serial), 0);
        async.elapse(const Duration(milliseconds: 200));
        expect(serial.writes, ['<+N>']);
        async.elapse(const Duration(seconds: 10));
        expect(serial.writes, ['<+N>', '<+N>', '<+N>']);

        transport.dispose();
        async.flushMicrotasks();
      });
    });

    test('stops at disconnect and leaves no timer', () {
      fakeAsync((async) {
        final serial = OwnershipSerialTransport();
        final transport = UnifiedDe1Transport(transport: serial);
        transport.connect();
        async.flushMicrotasks();

        transport.disconnect();
        async.flushMicrotasks();
        serial.writes.clear();

        expect(async.pendingTimers, isEmpty);
        async.elapse(const Duration(seconds: 30));
        expect(serial.writes, isEmpty);

        transport.dispose();
        async.flushMicrotasks();
      });
    });

    test('stops at dispose and leaves no timer', () {
      fakeAsync((async) {
        final serial = OwnershipSerialTransport();
        final transport = UnifiedDe1Transport(transport: serial);
        transport.connect();
        async.flushMicrotasks();

        transport.dispose();
        async.flushMicrotasks();

        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a second connect keeps one keepalive timer', () {
      fakeAsync((async) {
        final serial = OwnershipSerialTransport();
        final transport = UnifiedDe1Transport(transport: serial);
        transport.connect();
        async.flushMicrotasks();
        transport.connect();
        async.flushMicrotasks();
        serial.writes.clear();

        async.elapse(const Duration(milliseconds: 5100));
        expect(serial.writes, ['<+N>']);

        transport.dispose();
        async.flushMicrotasks();
      });
    });
  });

  group('serial resubscribe after a lost conversation', () {
    late OwnershipSerialTransport serial;
    late UnifiedDe1Transport transport;

    void connect(FakeAsync async) {
      serial = OwnershipSerialTransport();
      transport = UnifiedDe1Transport(transport: serial);
      transport.connect();
      async.flushMicrotasks();
      serial.writes.clear();
    }

    void close(FakeAsync async) {
      transport.dispose();
      async.flushMicrotasks();
    }

    test('a lone newline starting the stream resends every subscription', () {
      fakeAsync((async) {
        connect(async);

        serial.injectSerial('\n');
        async.flushMicrotasks();

        expect(serial.writes, _connectSubscriptions);
        expect(serial.writes, isNot(contains('<B>02')));
        close(async);
      });
    });

    test('a Bengle resubscribe adds <+S> and <-M>', () {
      fakeAsync((async) {
        connect(async);
        transport.subscribeBengleShotSample();
        async.flushMicrotasks();
        serial.writes.clear();

        serial.injectSerial('\n');
        async.flushMicrotasks();

        expect(serial.writes, _bengleSubscriptions);
        close(async);
      });
    });

    test(
      'a newline after a torn line and a gap resends every subscription',
      () {
        fakeAsync((async) {
          connect(async);
          serial.injectSerial('[M]0102');
          async.elapse(const Duration(seconds: 2));
          serial.writes.clear();

          serial.injectSerial('\n[N]0200\n');
          async.flushMicrotasks();

          expect(serial.writes, _connectSubscriptions);
          close(async);
        });
      },
    );

    test('a newline before the first line of a connect is ignored', () {
      fakeAsync((async) {
        serial = OwnershipSerialTransport()..ignoreAppLines = true;
        transport = UnifiedDe1Transport(transport: serial);
        transport.connect();
        async.flushMicrotasks();
        serial.writes.clear();

        serial.injectSerial('\n[N]0200\n');
        async.flushMicrotasks();

        expect(serial.writes, isEmpty);
        close(async);
      });
    });

    test('resubscribes once for one event', () {
      fakeAsync((async) {
        connect(async);
        serial.ignoreAppLines = true;

        serial.injectSerial('\n\n');
        async.flushMicrotasks();
        serial.injectSerial('\n');
        async.flushMicrotasks();

        expect(serial.writes, _connectSubscriptions);

        serial.injectSerial('[N]0200\n');
        serial.injectSerial('\n');
        async.flushMicrotasks();

        expect(serial.writes, [
          ..._connectSubscriptions,
          ..._connectSubscriptions,
        ]);
        close(async);
      });
    });

    test('normal frames never resubscribe', () {
      fakeAsync((async) {
        connect(async);
        const lines = '[N]0200\r\n[Q]002a000c\n[N]0200\n';

        for (final unit in lines.split('')) {
          serial.injectSerial(unit);
          async.elapse(const Duration(milliseconds: 1));
        }
        serial.injectSerial(lines);
        async.flushMicrotasks();

        expect(serial.writes, isEmpty);
        close(async);
      });
    });

    test('a short pause inside a line does not count as a torn line', () {
      fakeAsync((async) {
        connect(async);
        serial.injectSerial('[N]02');
        async.elapse(const Duration(milliseconds: 200));
        serial.injectSerial('00\n');
        async.flushMicrotasks();

        expect(serial.writes, isEmpty);
        close(async);
      });
    });

    test('no frame for 7 s resends every subscription', () {
      fakeAsync((async) {
        connect(async);
        serial.ignoreAppLines = true;

        async.elapse(const Duration(milliseconds: 6900));
        expect(serial.writes, ['<+N>']);

        async.elapse(const Duration(milliseconds: 200));
        expect(serial.writes, ['<+N>', ..._connectSubscriptions]);
        close(async);
      });
    });

    test('a DE1 that streams [M] but never answers <+N> stays quiet', () {
      fakeAsync((async) {
        connect(async);
        serial.ignoreAppLines = true;
        final shotSamples = Timer.periodic(
          const Duration(milliseconds: 250),
          (_) => serial.injectSerial(OwnershipSerialTransport.shotSampleFrame),
        );

        async.elapse(const Duration(seconds: 31));

        expect(serial.writes, List.filled(6, '<+N>'));
        shotSamples.cancel();
        close(async);
      });
    });

    test('[N] in reply to the keepalive keeps the silence check quiet', () {
      fakeAsync((async) {
        connect(async);

        async.elapse(const Duration(seconds: 31));

        expect(serial.writes, List.filled(6, '<+N>'));
        close(async);
      });
    });

    test('the keepalive takes back a stolen conversation and resubscribes', () {
      fakeAsync((async) {
        connect(async);
        serial.injectSerial('[N]0200\n');
        async.elapse(const Duration(seconds: 1));
        serial.stealConversation();

        async.elapse(const Duration(seconds: 4));

        expect(serial.writes, ['<+N>', ..._connectSubscriptions]);
        expect(serial.appOwnsConversation, isTrue);
        expect(
          serial.subscriptions,
          containsAll(['N', 'M', 'Q', 'K', 'E', 'I', 'R', 'T']),
        );
        close(async);
      });
    });
  });

  group('serial keepalive during a firmware transfer', () {
    test('neither keepalive nor resubscribe runs while held', () {
      fakeAsync((async) {
        final serial = OwnershipSerialTransport()..ignoreAppLines = true;
        final transport = UnifiedDe1Transport(transport: serial);
        transport.connect();
        async.flushMicrotasks();
        serial.writes.clear();

        final transfer = Completer<void>();
        transport.runWithoutSerialKeepalive(() => transfer.future);
        async.flushMicrotasks();
        expect(transport.serialKeepaliveHeld, isTrue);

        serial.injectSerial('\n');
        async.elapse(const Duration(seconds: 60));
        expect(serial.writes, isEmpty);

        transfer.complete();
        async.flushMicrotasks();
        expect(transport.serialKeepaliveHeld, isFalse);
        async.elapse(const Duration(milliseconds: 5100));
        expect(serial.writes, ['<+N>']);

        transport.dispose();
        async.flushMicrotasks();
      });
    });

    test('a transfer that ends after disconnect starts no timer', () {
      fakeAsync((async) {
        final serial = OwnershipSerialTransport();
        final transport = UnifiedDe1Transport(transport: serial);
        transport.connect();
        async.flushMicrotasks();

        final transfer = Completer<void>();
        transport.runWithoutSerialKeepalive(() => transfer.future);
        async.flushMicrotasks();
        transport.disconnect();
        async.flushMicrotasks();
        transfer.complete();
        async.flushMicrotasks();

        expect(async.pendingTimers, isEmpty);
        transport.dispose();
        async.flushMicrotasks();
      });
    });

    test('a failed transfer releases the hold', () {
      fakeAsync((async) {
        final serial = OwnershipSerialTransport();
        final transport = UnifiedDe1Transport(transport: serial);
        transport.connect();
        async.flushMicrotasks();

        Object? error;
        transport
            .runWithoutSerialKeepalive<void>(() async => throw StateError('x'))
            .catchError((Object e) => error = e);
        async.flushMicrotasks();

        expect(error, isA<StateError>());
        expect(transport.serialKeepaliveHeld, isFalse);
        transport.dispose();
        async.flushMicrotasks();
      });
    });
  });
}
