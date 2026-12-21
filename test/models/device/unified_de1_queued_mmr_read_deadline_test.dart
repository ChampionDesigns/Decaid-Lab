import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/data/step_shaper.dart';
import 'package:reaprime/src/models/device/device.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart'
    show StepShaperReadTimings;
import 'package:reaprime/src/models/device/transport/serial_port.dart';
import 'package:reaprime/src/models/errors.dart';
import 'package:reaprime/src/services/serial/serial_writer.dart';

import '../../helpers/fake_ble_transport.dart';
import '../../helpers/profile_upload_transport.dart';
import '../../helpers/step_shaper_defaults_fixtures.dart';
import '../../helpers/step_shaper_machine_transport.dart';
import '../../helpers/step_shaper_report_harness.dart';

const _blockSlots = [21, 22, 23, 24];
const _bound = Timeout(Duration(seconds: 10));
const _uploadLimit = Duration(seconds: 5);

int _addressOf(Uint8List data) => data[1] << 16 | data[2] << 8 | data[3];

bool _isDefaultsRead(Uint8List data) =>
    _addressOf(data) == (curveShaperDefaultsAddress & 0xFFFFFF) ||
    _addressOf(data) == (curveShaperDefaultsTailAddress & 0xFFFFFF);

bool _isReportRead(Uint8List data) =>
    data[0] != 0 &&
    (_addressOf(data) == stepShaperReportAddress ||
        _addressOf(data) == stepShaperReportAddress + 16);

bool _isProbeRead(Uint8List data) =>
    data[0] == 0 && _addressOf(data) == stepShaperReportAddress;

bool _isSteamFlowWrite(Uint8List data) =>
    _addressOf(data) == (MMRItem.targetSteamFlow.address & 0xFFFFFF);

class _StallTransport extends StepShaperMachineTransport {
  _StallTransport() {
    curveShaperProbeFlags = 0x02;
  }

  bool Function(String characteristicUUID, Uint8List data)? stallWhen;
  final _release = Completer<void>();
  final List<Uint8List> stalled = [];
  List<int>? defaultsBlock;
  bool Function(Uint8List data)? holdDispatchWhen;
  final _dispatchRelease = Completer<void>();
  final List<Uint8List> heldDispatch = [];
  int refusedDispatch = 0;

  void release() {
    if (!_release.isCompleted) _release.complete();
  }

  void releaseDispatch() {
    if (!_dispatchRelease.isCompleted) _dispatchRelease.complete();
  }

  @override
  Future<void> writeGuarded(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    Duration? timeout,
    required void Function() beforeDispatch,
  }) async {
    final hold = holdDispatchWhen;
    if (hold != null && data.length >= 4 && hold(data)) {
      heldDispatch.add(data);
      await _dispatchRelease.future;
    }
    return super.writeGuarded(
      serviceUUID,
      characteristicUUID,
      data,
      timeout: timeout,
      beforeDispatch: () {
        try {
          beforeDispatch();
        } catch (_) {
          refusedDispatch++;
          rethrow;
        }
      },
    );
  }

  Iterable<FakeBleWrite> get headers =>
      writes.where((w) => w.characteristicUUID == Endpoint.headerWrite.uuid);

  List<int> get slotWrites => [
    for (final w in writes)
      if (w.characteristicUUID == Endpoint.frameWrite.uuid &&
          _blockSlots.contains(w.data[0]))
        w.data[0],
  ];

  List<FakeBleWrite> get defaultsReads => writes
      .where(
        (w) =>
            w.characteristicUUID == Endpoint.readFromMMR.uuid &&
            _isDefaultsRead(w.data),
      )
      .toList();

  @override
  Future<void> write(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    bool withResponse = true,
    Duration? timeout,
  }) async {
    final stall = stallWhen;
    if (stall != null && data.length >= 4 && stall(characteristicUUID, data)) {
      stalled.add(data);
      await _release.future;
    }
    await super.write(
      serviceUUID,
      characteristicUUID,
      data,
      withResponse: withResponse,
      timeout: timeout,
    );
    final block = defaultsBlock;
    if (block == null ||
        characteristicUUID != Endpoint.readFromMMR.uuid ||
        !_isDefaultsRead(data)) {
      return;
    }
    final payload = _addressOf(data) == (curveShaperDefaultsAddress & 0xFFFFFF)
        ? defaultsHead(block)
        : defaultsTail(block);
    final reply = Uint8List(20)
      ..setRange(0, 4, data)
      ..setRange(4, 4 + payload.length, payload);
    scheduleMicrotask(() => emitNotification(Endpoint.readFromMMR, reply));
  }
}

Profile _plainProfile() => Profile.fromJson(
  jsonDecode(File('assets/defaultProfiles/7g_basket.json').readAsStringSync())
      as Map<String, dynamic>,
);

Future<(Bengle, _StallTransport)> _connect({
  StepShaperReadTimings timings = nsTimings,
}) async {
  final transport = _StallTransport();
  addTearDown(transport.dispose);
  addTearDown(transport.release);
  addTearDown(transport.releaseDispatch);
  final bengle = Bengle(transport: transport, stepShaperReadTimings: timings);
  addTearDown(bengle.onDisconnect);
  await nsConnect(bengle, transport);
  return (bengle, transport);
}

class _WriterSerialTransport extends ProfileUploadSerialTransport {
  _WriterSerialTransport() {
    writer = SerialWriter.withCommandHandler((bytes) async {
      await hold?.future;
      await super.writeCommand(utf8.decode(bytes).trimRight());
    });
  }

  late final SerialWriter writer;
  Completer<void>? hold;
  final List<String> disconnectedOn = [];

  @override
  Future<void> writeCommand(String command) async {
    try {
      await writer.write(utf8.encode('$command\n'));
    } catch (_) {
      disconnectedOn.add(command);
      rethrow;
    }
  }

  @override
  Future<void> writeCommandGuarded(
    String command, {
    required void Function() beforeDispatch,
  }) async {
    try {
      await writer.writeGuarded(
        utf8.encode('$command\n'),
        beforeDispatch: beforeDispatch,
      );
    } on SerialGuardedWriteException {
      rethrow;
    } catch (_) {
      disconnectedOn.add(command);
      rethrow;
    }
  }

  List<Future<void>> saturate() {
    hold = Completer<void>();
    final pending = <Future<void>>[];
    for (var i = 0; i < 64; i++) {
      final write = writer.write(utf8.encode('<+M>\n'));
      write.ignore();
      pending.add(write);
    }
    for (var i = 0; i < 8; i++) {
      final write = writer.writeGuarded(
        utf8.encode('<+M>\n'),
        beforeDispatch: () {},
      );
      write.ignore();
      pending.add(write);
    }
    return pending;
  }

  void drain() {
    final pending = hold;
    if (pending != null && !pending.isCompleted) pending.complete();
  }
}

void main() {
  group('a queued MMR read has one deadline', () {
    test('a later profile upload goes ahead when a defaults read write '
        'stalls; the read fails and is not cached', () async {
      final (bengle, transport) = await _connect();
      transport
        ..defaultsBlock = firmwareDefaultBlock
        ..stallWhen = (uuid, data) =>
            uuid == Endpoint.readFromMMR.uuid && _isDefaultsRead(data);

      final read = bengle.readStepShaperDefaults();
      final readFailure = expectLater(
        read,
        throwsA(isA<MmrTimeoutException>()),
      );
      await nsUntil(() => transport.stalled.isNotEmpty);
      await bengle.setProfile(_plainProfile()).timeout(_uploadLimit);
      await readFailure;

      expect(transport.headers, hasLength(1));

      transport
        ..stallWhen = null
        ..release();
      await nsUntil(() => transport.defaultsReads.isNotEmpty);
      final defaults = await bengle.readStepShaperDefaults();

      expect(defaults.supported, isTrue);
    }, timeout: _bound);

    test('a later profile upload goes ahead when a reg 66 report read write '
        'stalls during a shot', () async {
      final (bengle, transport) = await _connect();
      transport.stallWhen = (uuid, data) =>
          uuid == Endpoint.readFromMMR.uuid && _isReportRead(data);

      transport.enterState(nsEspresso);
      await nsUntil(() => transport.stalled.isNotEmpty);
      await bengle.setProfile(nsProfile()).timeout(_uploadLimit);

      expect(transport.headers, hasLength(1));
      expect(transport.slotWrites, _blockSlots);
      expect(
        transport.stalled,
        hasLength(1),
        reason: 'the timed-out read marks reg 66 unanswered for the link',
      );
      expect(transport.reportRequests, isEmpty);
    }, timeout: _bound);

    test('a reg 66 shot read that times out before it is sent does not '
        'stop the reg 66 reads of the next shot', () async {
      final (bengle, transport) = await _connect();
      transport.stallWhen = (uuid, data) =>
          uuid == Endpoint.writeToMMR.uuid && _isSteamFlowWrite(data);
      final holder = bengle.setSteamFlow(1.0);
      holder.ignore();
      await nsUntil(() => transport.stalled.isNotEmpty);

      transport.enterState(nsEspresso);
      // real-time-test: the shot read must reach its real 100 ms deadline while it waits for MMR admission
      await Future<void>.delayed(const Duration(milliseconds: 300));
      transport
        ..stallWhen = null
        ..release();
      await holder;
      expect(transport.reportRequests, isEmpty);

      transport.enterState(nsIdle);
      await pumpEventQueue();
      transport.enterState(nsEspresso);
      await nsUntil(
        () => transport.reportRequests.isNotEmpty,
        reason:
            'a read that was never sent is not a reg 66 that does '
            'not answer',
      );
    }, timeout: _bound);

    test('a reg 66 shot read whose deadline ends before dispatch does not '
        'stop the reg 66 reads of the next shot', () async {
      final (bengle, transport) = await _connect();
      transport.holdDispatchWhen = (data) =>
          _addressOf(data) == stepShaperReportAddress;

      transport.enterState(nsEspresso);
      await nsUntil(() => transport.heldDispatch.isNotEmpty);
      // real-time-test: the held shot read must reach its real 100 ms deadline before dispatch
      await Future<void>.delayed(const Duration(milliseconds: 300));
      transport
        ..holdDispatchWhen = null
        ..releaseDispatch();
      await pumpEventQueue();
      expect(
        transport.refusedDispatch,
        greaterThanOrEqualTo(1),
        reason: 'the read whose deadline ended is not sent',
      );

      transport.enterState(nsIdle);
      await pumpEventQueue();
      transport.enterState(nsEspresso);
      await nsUntil(
        () => transport.reportRequests.isNotEmpty,
        reason:
            'a read that was never sent is not a reg 66 that does '
            'not answer',
      );
    }, timeout: _bound);

    test('a reg 66 shot read sent after a long MMR admission wait gets its '
        'full reply window', () async {
      final (bengle, transport) = await _connect(
        timings: const StepShaperReadTimings(
          firstReadDelay: Duration(milliseconds: 20),
          retryDelay: Duration(milliseconds: 150),
          requestTimeout: Duration(milliseconds: 400),
        ),
      );
      final replyRelease = Completer<void>();
      addTearDown(() {
        if (!replyRelease.isCompleted) replyRelease.complete();
      });
      transport.stallWhen = (uuid, data) =>
          uuid == Endpoint.writeToMMR.uuid && _isSteamFlowWrite(data);
      final holder = bengle.setSteamFlow(1.0);
      holder.ignore();
      await nsUntil(() => transport.stalled.isNotEmpty);

      transport.enterState(nsEspresso);
      // real-time-test: the shot read must wait 300 ms of its 400 ms request timeout for MMR admission
      await Future<void>.delayed(const Duration(milliseconds: 300));
      transport
        ..replyGate = replyRelease.future
        ..stallWhen = null
        ..release();
      await holder;
      await nsUntil(() => transport.reportRequests.isNotEmpty);
      // real-time-test: the reply comes 250 ms after the send, past the time left from the request
      await Future<void>.delayed(const Duration(milliseconds: 250));
      replyRelease.complete();
      await nsUntil(() => transport.reportRequests.length >= 3);
      final firstShotReads = transport.reportRequests.length;

      transport.enterState(nsIdle);
      await pumpEventQueue();
      transport.enterState(nsEspresso);
      await nsUntil(
        () => transport.reportRequests.length > firstShotReads,
        reason:
            'a read that got its reply in its own window is not a '
            'reg 66 that does not answer',
      );
    }, timeout: _bound);

    test('a probe whose write stalls fails the upload before any write; the '
        'same profile again probes and uploads', () async {
      final (bengle, transport) = await _connect();
      transport.stallWhen = (uuid, data) =>
          uuid == Endpoint.readFromMMR.uuid && _isProbeRead(data);

      await expectLater(
        bengle.setProfile(nsProfile()).timeout(_uploadLimit),
        throwsA(isA<MmrTimeoutException>()),
      );
      expect(transport.headers, isEmpty);
      expect(transport.slotWrites, isEmpty);

      transport
        ..stallWhen = null
        ..release();
      await bengle.setProfile(nsProfile()).timeout(_uploadLimit);

      expect(transport.headers, hasLength(1));
      expect(transport.slotWrites, _blockSlots);
    }, timeout: _bound);

    test('a probe that cannot get MMR admission fails the upload at the '
        'admission ceiling before any write', () async {
      final (bengle, transport) = await _connect();
      transport.stallWhen = (uuid, data) =>
          uuid == Endpoint.writeToMMR.uuid && _isSteamFlowWrite(data);
      final holder = bengle.setSteamFlow(1.0);
      holder.ignore();
      await nsUntil(() => transport.stalled.isNotEmpty);

      final waited = Stopwatch()..start();
      await expectLater(
        bengle.setProfile(nsProfile()).timeout(_uploadLimit),
        throwsA(isA<MmrTimeoutException>()),
      );
      waited.stop();

      expect(
        waited.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 2900)),
      );
      expect(transport.headers, isEmpty);
      expect(transport.slotWrites, isEmpty);
      transport
        ..stallWhen = null
        ..release();
      await holder;
    }, timeout: _bound);

    test('a bounded read ignores a matching reply that arrives before its '
        'own dispatch', () async {
      final (bengle, transport) = await _connect();
      transport
        ..defaultsBlock = firmwareDefaultBlock
        ..holdDispatchWhen = (data) =>
            _addressOf(data) == (curveShaperDefaultsAddress & 0xFFFFFF);

      final read = bengle.readStepShaperDefaults();
      await nsUntil(() => transport.heldDispatch.isNotEmpty);
      final staleHead = Uint8List(20)
        ..setRange(0, 4, transport.heldDispatch.single)
        ..setRange(4, 20, defaultsHead(zeroDefaultBlock));
      transport.emitNotification(Endpoint.readFromMMR, staleHead);
      await pumpEventQueue();
      transport
        ..holdDispatchWhen = null
        ..releaseDispatch();

      expect(
        (await read).settings,
        StepShaper.fromBlockBytes(firmwareDefaultBlock),
      );
    }, timeout: _bound);

    test('a defaults read that cannot get MMR admission fails at its '
        'deadline and sends nothing', () async {
      final (bengle, transport) = await _connect();
      transport
        ..defaultsBlock = firmwareDefaultBlock
        ..stallWhen = (uuid, data) =>
            uuid == Endpoint.writeToMMR.uuid && _isSteamFlowWrite(data);
      final holder = bengle.setSteamFlow(1.0);
      holder.ignore();
      await nsUntil(() => transport.stalled.isNotEmpty);

      await expectLater(
        bengle.readStepShaperDefaults().timeout(_uploadLimit),
        throwsA(isA<MmrTimeoutException>()),
      );
      expect(transport.defaultsReads, isEmpty);

      transport
        ..stallWhen = null
        ..release();
      await holder;
      expect((await bengle.readStepShaperDefaults()).supported, isTrue);
      expect(transport.defaultsReads, isNotEmpty);
    }, timeout: _bound);
  });

  group('a queued MMR read on a full serial queue', () {
    test('fails with the typed queue-full error and keeps the link', () async {
      final transport = _WriterSerialTransport();
      addTearDown(transport.dispose);
      addTearDown(transport.writer.close);
      addTearDown(transport.drain);
      transport.mmrValues[MMRItem.v13Model.address] = 129;
      final bengle = Bengle(
        transport: transport,
        stepShaperReadTimings: nsTimings,
      );
      addTearDown(bengle.onDisconnect);
      await bengle.onConnect();
      await nsSettleConnectRead();

      final filler = transport.saturate();
      await expectLater(
        bengle.readStepShaperDefaults().timeout(_uploadLimit),
        throwsA(isA<SerialGuardedWriteQueueFullException>()),
      );

      expect(
        transport.disconnectedOn.where(
          (c) => c.startsWith('<${Endpoint.readFromMMR.representation}>'),
        ),
        isEmpty,
      );
      expect(await transport.connectionState.first, ConnectionState.connected);

      transport.drain();
      await Future.wait(filler.map((f) => f.catchError((Object _) {})));
      final defaults = await bengle.readStepShaperDefaults().timeout(
        _uploadLimit,
      );
      expect(defaults.supported, isFalse);
    }, timeout: _bound);
  });
}

Future<void> nsSettleConnectRead() async {
  // real-time-test: the Bengle connect read runs on its real 100 ms request timeout
  await Future<void>.delayed(const Duration(milliseconds: 150));
}
