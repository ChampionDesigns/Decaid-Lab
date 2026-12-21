import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/data/step_shaper.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';
import 'package:reaprime/src/models/device/step_shaper_defaults.dart';
import 'package:reaprime/src/models/errors.dart';

import '../../helpers/fake_ble_transport.dart';
import '../../helpers/step_shaper_defaults_fixtures.dart';
import '../../helpers/step_shaper_machine_transport.dart';

const _bengleModel = 128;
const _blockSlots = [21, 22, 23, 24];
const _curveShaperLatched = 0x00803974;

int _addressOf(Uint8List data) => data[1] << 16 | data[2] << 8 | data[3];

class _DefaultsTransport extends StepShaperMachineTransport {
  List<int>? head;
  List<int>? tail;
  int? probeFlags;
  bool answerProbeAsUnknownAddress = false;
  bool answerProbeMalformed = false;
  bool answerDefaultsAsUnknownAddress = false;

  List<FakeBleWrite> readsAt(int address) => writes
      .where(
        (w) =>
            w.characteristicUUID == Endpoint.readFromMMR.uuid &&
            w.data.length >= 4 &&
            _addressOf(w.data) == (address & 0xFFFFFF),
      )
      .toList();

  List<FakeBleWrite> get probeReads =>
      readsAt(_curveShaperLatched).where((w) => w.data[0] == 0).toList();

  @override
  Future<void> write(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    bool withResponse = true,
    Duration? timeout,
  }) async {
    await super.write(
      serviceUUID,
      characteristicUUID,
      data,
      withResponse: withResponse,
      timeout: timeout,
    );
    if (characteristicUUID != Endpoint.readFromMMR.uuid || data.length < 4) {
      return;
    }
    final address = _addressOf(data);
    if (address == (_curveShaperLatched & 0xFFFFFF) && data[0] == 0) {
      if (answerProbeAsUnknownAddress) {
        _reply(_unknownAddressReply(data));
      } else if (answerProbeMalformed) {
        _reply(_reply4(data, [0, 0, 0, 0x02]));
      } else if (probeFlags != null) {
        _reply(_reply4(data, [0, 0, 0, probeFlags!])..[0] = 4);
      }
      return;
    }
    final payload = switch (address) {
      final a when a == (curveShaperDefaultsAddress & 0xFFFFFF) => head,
      final a when a == (curveShaperDefaultsTailAddress & 0xFFFFFF) => tail,
      _ => null,
    };
    final isDefaultsRead =
        address == (curveShaperDefaultsAddress & 0xFFFFFF) ||
        address == (curveShaperDefaultsTailAddress & 0xFFFFFF);
    if (isDefaultsRead && answerDefaultsAsUnknownAddress) {
      _reply(_unknownAddressReply(data));
    } else if (payload != null) {
      _reply(_reply4(data, payload));
    }
  }

  Uint8List _reply4(Uint8List request, List<int> payload) {
    final reply = Uint8List(20)..setRange(0, 4, request);
    reply.setRange(4, 4 + payload.length, payload);
    return reply;
  }

  Uint8List _unknownAddressReply(Uint8List request) => Uint8List(20)
    ..[0] = 4
    ..setRange(1, 4, request.sublist(1, 4));

  void _reply(Uint8List reply) {
    final cb = subscribers[Endpoint.readFromMMR.uuid];
    if (cb != null) scheduleMicrotask(() => cb(reply));
  }
}

Map<String, dynamic> _profileJson() =>
    jsonDecode(File('assets/defaultProfiles/7g_basket.json').readAsStringSync())
        as Map<String, dynamic>;

Profile _shapedProfile() => Profile.fromJson(
  _profileJson()
    ..['step_shaper'] = {
      'pump_curve': [
        {'pressure': 1.0, 'flow': 20.0},
        {'pressure': 3.0, 'flow': 12.0},
      ],
      'flow_tau': 0.5,
      'pressure_tau': 0.5,
    },
);

Profile _plainProfile() =>
    Profile.fromJson(_profileJson()..remove('step_shaper'));

Future<(Bengle, _DefaultsTransport)> _connectBengle() async {
  final transport = _DefaultsTransport();
  addTearDown(transport.dispose);
  transport.queuePaletteHydrationResponses();
  transport.queueOnConnectResponses(
    v13Model: _bengleModel,
    profileModeCaps: 0x7,
  );
  final bengle = Bengle(transport: transport);
  await bengle.onConnect();
  await transport.completeStepShaperConnectRead();
  transport.writes.clear();
  return (bengle, transport);
}

Iterable<FakeBleWrite> _frames(FakeBleTransport transport) => transport.writes
    .where((w) => w.characteristicUUID == Endpoint.frameWrite.uuid);

List<int> _slotWrites(FakeBleTransport transport) => [
  for (final w in _frames(transport))
    if (_blockSlots.contains(w.data[0])) w.data[0],
];

void main() {
  group('CurveShaperDefaults row 71 read', () {
    test('a Bengle reads 16 bytes at 0x00803AD0 and 12 at 0x00803AE0 and '
        'decodes the firmware default block', () async {
      final (bengle, transport) = await _connectBengle();
      transport
        ..head = defaultsHead(firmwareDefaultBlock)
        ..tail = defaultsTail(firmwareDefaultBlock);

      final defaults = await bengle.readStepShaperDefaults();

      expect(
        defaults,
        StepShaperDefaults.available(
          StepShaper.fromBlockBytes(firmwareDefaultBlock),
        ),
      );
      final head = transport.readsAt(curveShaperDefaultsAddress);
      final tail = transport.readsAt(curveShaperDefaultsTailAddress);
      expect(head, hasLength(1));
      expect(tail, hasLength(1));
      expect(head.single.data[0], 3, reason: 'Len 3 = 16 bytes');
      expect(tail.single.data[0], 3, reason: 'Len 3 = 16 bytes');
    });

    test('the zero block decodes as settings with no points', () async {
      final (bengle, transport) = await _connectBengle();
      transport
        ..head = defaultsHead(zeroDefaultBlock)
        ..tail = defaultsTail(zeroDefaultBlock);

      final defaults = await bengle.readStepShaperDefaults();

      expect(defaults.supported, isTrue);
      expect(defaults.settings!.pumpCurve, isEmpty);
    });

    test('the absent-row reply (Len 4, zeros) is unsupported and needs one '
        'read', () async {
      final (bengle, transport) = await _connectBengle();
      transport.answerDefaultsAsUnknownAddress = true;

      final defaults = await bengle.readStepShaperDefaults();

      expect(defaults, const StepShaperDefaults.unsupported());
      expect(transport.readsAt(curveShaperDefaultsAddress), hasLength(1));
      expect(transport.readsAt(curveShaperDefaultsTailAddress), isEmpty);
    });

    test('a block version other than 2 is unsupported', () async {
      final (bengle, transport) = await _connectBengle();
      final version3 = [3, ...firmwareDefaultBlock.skip(1)];
      transport
        ..head = defaultsHead(version3)
        ..tail = defaultsTail(version3);

      expect(
        await bengle.readStepShaperDefaults(),
        isNot(predicate<StepShaperDefaults>((d) => d.supported)),
      );
      expect(transport.readsAt(curveShaperDefaultsTailAddress), isEmpty);
    });

    test('the result is cached for the connection', () async {
      final (bengle, transport) = await _connectBengle();
      transport
        ..head = defaultsHead(firmwareDefaultBlock)
        ..tail = defaultsTail(firmwareDefaultBlock);

      final first = await bengle.readStepShaperDefaults();
      final second = await bengle.readStepShaperDefaults();

      expect(second, first);
      expect(transport.readsAt(curveShaperDefaultsAddress), hasLength(1));
    });

    test(
      'a disconnect clears the cache; the next request reads again',
      () async {
        final (bengle, transport) = await _connectBengle();
        transport
          ..head = defaultsHead(firmwareDefaultBlock)
          ..tail = defaultsTail(firmwareDefaultBlock);
        await bengle.readStepShaperDefaults();

        await bengle.onDisconnect();
        transport
          ..head = defaultsHead(zeroDefaultBlock)
          ..tail = defaultsTail(zeroDefaultBlock);
        final after = await bengle.readStepShaperDefaults();

        expect(after.settings!.pumpCurve, isEmpty);
        expect(transport.readsAt(curveShaperDefaultsAddress), hasLength(2));
      },
    );

    test(
      'a new connect clears the cache; the next request reads again',
      () async {
        final (bengle, transport) = await _connectBengle();
        transport
          ..head = defaultsHead(firmwareDefaultBlock)
          ..tail = defaultsTail(firmwareDefaultBlock);
        await bengle.readStepShaperDefaults();

        transport
          ..queuePaletteHydrationResponses()
          ..queueOnConnectResponses(
            v13Model: _bengleModel,
            profileModeCaps: 0x7,
          );
        await bengle.onConnect();
        await transport.completeStepShaperConnectRead();
        transport
          ..head = defaultsHead(zeroDefaultBlock)
          ..tail = defaultsTail(zeroDefaultBlock);
        final after = await bengle.readStepShaperDefaults();

        expect(after.settings!.pumpCurve, isEmpty);
        expect(transport.readsAt(curveShaperDefaultsAddress), hasLength(2));
      },
    );

    test('two requests at the same time share one read', () async {
      final (bengle, transport) = await _connectBengle();
      transport
        ..head = defaultsHead(firmwareDefaultBlock)
        ..tail = defaultsTail(firmwareDefaultBlock);

      final both = await Future.wait([
        bengle.readStepShaperDefaults(),
        bengle.readStepShaperDefaults(),
      ]);

      expect(both[0], both[1]);
      expect(both[0].supported, isTrue);
      expect(transport.readsAt(curveShaperDefaultsAddress), hasLength(1));
    });

    test('a read that ends after a disconnect is not kept', () async {
      final (bengle, transport) = await _connectBengle();
      transport
        ..head = defaultsHead(firmwareDefaultBlock)
        ..tail = defaultsTail(firmwareDefaultBlock);

      final inFlight = bengle.readStepShaperDefaults();
      await bengle.onDisconnect();
      await inFlight.then((_) {}, onError: (_) {});
      transport
        ..head = defaultsHead(zeroDefaultBlock)
        ..tail = defaultsTail(zeroDefaultBlock);
      final after = await bengle.readStepShaperDefaults();

      expect(after.settings!.pumpCurve, isEmpty);
      expect(transport.readsAt(curveShaperDefaultsAddress), hasLength(2));
    });

    test('a read with no reply fails, is not cached, and the next request '
        'reads again', () async {
      final (bengle, transport) = await _connectBengle();

      await expectLater(bengle.readStepShaperDefaults(), throwsA(anything));
      transport
        ..head = defaultsHead(firmwareDefaultBlock)
        ..tail = defaultsTail(firmwareDefaultBlock);
      final defaults = await bengle.readStepShaperDefaults();

      expect(defaults.supported, isTrue);
      expect(transport.readsAt(curveShaperDefaultsAddress), hasLength(2));
    });

    test('a stock DE1 is unsupported and sends no read', () async {
      final transport = _DefaultsTransport();
      addTearDown(transport.dispose);
      transport.queueOnConnectResponses(v13Model: 1, profileModeCaps: 0x7);
      final de1 = UnifiedDe1(transport: transport);
      await de1.onConnect();
      transport.writes.clear();

      expect(
        await de1.readStepShaperDefaults(),
        isNot(predicate<StepShaperDefaults>((d) => d.supported)),
      );
      expect(transport.readsAt(curveShaperDefaultsAddress), isEmpty);
    });

    test('the read waits for a profile upload in progress', () async {
      final (bengle, transport) = await _connectBengle();
      transport
        ..head = defaultsHead(firmwareDefaultBlock)
        ..tail = defaultsTail(firmwareDefaultBlock);
      final gate = Completer<void>();
      transport.frameWriteGate = gate.future;

      final upload = bengle.setProfile(_plainProfile());
      await pumpEventQueue();
      final read = bengle.readStepShaperDefaults();
      await pumpEventQueue();
      expect(transport.readsAt(curveShaperDefaultsAddress), isEmpty);

      transport.frameWriteGate = null;
      gate.complete();
      await upload;
      await read;

      final kinds = [
        for (final w in transport.writes)
          w.characteristicUUID == Endpoint.readFromMMR.uuid &&
                  _addressOf(w.data) == (curveShaperDefaultsAddress & 0xFFFFFF)
              ? 'defaults'
              : w.characteristicUUID == Endpoint.frameWrite.uuid
              ? 'frame'
              : 'other',
      ];
      expect(kinds.lastIndexOf('frame'), lessThan(kinds.indexOf('defaults')));
    });
  });

  group('the firmware check before the Step Shaper slot write', () {
    late List<LogRecord> warnings;
    late StreamSubscription<LogRecord> logs;

    setUp(() {
      warnings = [];
      Logger.root.level = Level.ALL;
      logs = Logger.root.onRecord.listen((r) {
        if (r.level >= Level.WARNING) warnings.add(r);
      });
    });

    tearDown(() => logs.cancel());

    test('the unknown-address probe reply (Len 4, zeros) writes no slots, '
        'uploads the steps and logs one warning', () async {
      final (bengle, transport) = await _connectBengle();
      transport.answerProbeAsUnknownAddress = true;
      final profile = _shapedProfile();

      await bengle.setProfile(profile);

      expect(transport.probeReads, hasLength(1));
      expect(_slotWrites(transport), isEmpty);
      expect(
        _frames(transport).where((w) => w.data[0] < profile.steps.length),
        hasLength(profile.steps.length),
      );
      expect(
        _frames(transport).where((w) => w.data[0] == profile.steps.length),
        hasLength(1),
        reason: 'the tail frame',
      );
      expect(
        warnings.where((r) => r.message.contains('Step Shaper')),
        hasLength(1),
      );
    });

    test('a probe with the version 2 bit writes slots 21-24', () async {
      final (bengle, transport) = await _connectBengle();
      transport.probeFlags = 0x02;

      await bengle.setProfile(_shapedProfile());

      expect(transport.probeReads, hasLength(1));
      expect(_slotWrites(transport), _blockSlots);
    });

    test('the probe runs before the header write', () async {
      final (bengle, transport) = await _connectBengle();
      transport.probeFlags = 0x02;

      await bengle.setProfile(_shapedProfile());

      final probe = transport.writes.indexOf(transport.probeReads.single);
      final header = transport.writes.indexWhere(
        (w) => w.characteristicUUID == Endpoint.headerWrite.uuid,
      );
      expect(probe, lessThan(header));
    });

    test('a probe with no reply fails the upload before any write', () async {
      final (bengle, transport) = await _connectBengle();

      await expectLater(
        bengle.setProfile(_shapedProfile()),
        throwsA(isA<MmrTimeoutException>()),
      );

      expect(transport.probeReads, hasLength(1));
      expect(
        transport.writes.where(
          (w) => w.characteristicUUID == Endpoint.headerWrite.uuid,
        ),
        isEmpty,
      );
      expect(_frames(transport), isEmpty);
    });

    test('a malformed probe reply fails the upload before any write', () async {
      final (bengle, transport) = await _connectBengle();
      transport.answerProbeMalformed = true;

      await expectLater(
        bengle.setProfile(_shapedProfile()),
        throwsA(isA<StateError>()),
      );

      expect(transport.probeReads, hasLength(1));
      expect(
        transport.writes.where(
          (w) => w.characteristicUUID == Endpoint.headerWrite.uuid,
        ),
        isEmpty,
      );
      expect(_frames(transport), isEmpty);
    });

    test('after a probe with no reply, the same profile again probes and '
        'writes slots 21-24 when the probe answers', () async {
      final (bengle, transport) = await _connectBengle();
      final profile = _shapedProfile();

      await expectLater(
        bengle.setProfile(profile),
        throwsA(isA<MmrTimeoutException>()),
      );
      expect(_slotWrites(transport), isEmpty);

      transport
        ..probeFlags = 0x02
        ..writes.clear();
      await bengle.setProfile(profile);

      expect(transport.probeReads, hasLength(1));
      expect(_slotWrites(transport), _blockSlots);
    });

    test('after a malformed probe reply, the same profile again probes and '
        'writes slots 21-24 when the probe answers', () async {
      final (bengle, transport) = await _connectBengle();
      transport.answerProbeMalformed = true;
      final profile = _shapedProfile();

      await expectLater(bengle.setProfile(profile), throwsA(isA<StateError>()));
      expect(_slotWrites(transport), isEmpty);

      transport
        ..answerProbeMalformed = false
        ..probeFlags = 0x02
        ..writes.clear();
      await bengle.setProfile(profile);

      expect(transport.probeReads, hasLength(1));
      expect(_slotWrites(transport), _blockSlots);
    });

    test('after a probe with a clear version 2 bit, the same profile again '
        'sends nothing', () async {
      final (bengle, transport) = await _connectBengle();
      transport.probeFlags = 0x00;
      final profile = _shapedProfile();

      await bengle.setProfile(profile);
      expect(_slotWrites(transport), isEmpty);

      transport
        ..probeFlags = 0x02
        ..writes.clear();
      await bengle.setProfile(profile);

      expect(transport.probeReads, isEmpty);
      expect(_frames(transport), isEmpty);
      expect(
        warnings.where((r) => r.message.contains('Step Shaper')),
        hasLength(1),
      );
    });

    test('a profile with no block sends no probe', () async {
      final (bengle, transport) = await _connectBengle();

      await bengle.setProfile(_plainProfile());

      expect(transport.probeReads, isEmpty);
      expect(_slotWrites(transport), isEmpty);
    });

    test('no write goes to row 71', () async {
      final (bengle, transport) = await _connectBengle();
      transport
        ..probeFlags = 0x02
        ..head = defaultsHead(firmwareDefaultBlock)
        ..tail = defaultsTail(firmwareDefaultBlock);

      await bengle.readStepShaperDefaults();
      await bengle.setProfile(_shapedProfile());

      final row71Writes = transport.writes.where(
        (w) =>
            w.characteristicUUID == Endpoint.writeToMMR.uuid &&
            _addressOf(w.data) >= (curveShaperDefaultsAddress & 0xFFFFFF) &&
            _addressOf(w.data) < ((curveShaperDefaultsAddress + 28) & 0xFFFFFF),
      );
      expect(row71Writes, isEmpty);
    });
  });
}
