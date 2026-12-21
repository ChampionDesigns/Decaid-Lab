import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/device/de1_rawmessage.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/bengle/mock_bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1.dart';

import '../../helpers/fake_ble_transport.dart';

const _bengleModel = 128;

const _profile = Profile(
  version: '2',
  title: 'emulation',
  notes: '',
  author: 'test',
  beverageType: BeverageType.espresso,
  steps: [
    ProfileStepPressure(
      name: 'pour',
      pressure: 9.0,
      seconds: 30,
      temperature: 92,
      sensor: TemperatureSensor.coffee,
      transition: TransitionType.fast,
      volume: 0,
    ),
    ProfileStepFlow(
      name: 'decline',
      flow: 2.0,
      seconds: 20,
      temperature: 90,
      sensor: TemperatureSensor.coffee,
      transition: TransitionType.smooth,
      volume: 0,
    ),
  ],
  targetVolumeCountStart: 0,
  tankTemperature: 0,
);

Profile _fromJsonWith({
  bool? oldDe1EmulationKey,
  Map<String, dynamic>? stepShaper,
}) {
  final json =
      jsonDecode(jsonEncode(_profile.toJson())) as Map<String, dynamic>;
  if (oldDe1EmulationKey != null) json['de1_emulation'] = oldDe1EmulationKey;
  if (stepShaper != null) json['step_shaper'] = stepShaper;
  return Profile.fromJson(json);
}

Map<String, dynamic> _stepShaper() => {
  'version': 2,
  'pump_curve': [
    {'pressure': 1.0, 'flow': 20.0},
    {'pressure': 9.0, 'flow': 5.0},
  ],
  'flow_tau': 0.5,
  'flow_mode': 'both',
  'pressure_tau': 0.5,
  'pressure_mode': 'both',
  'pressure_ramp_tau': 1.0,
};

const _blockSlots = [21, 22, 23, 24];

Iterable<int> _blockSlotsWritten(FakeBleTransport transport) => transport.writes
    .where(
      (w) =>
          w.characteristicUUID == Endpoint.frameWrite.uuid &&
          _blockSlots.contains(w.data[0]),
    )
    .map((w) => w.data[0]);

const _featureCapsAddress = 0x00803970;

bool _isMmrReadOf(FakeBleWrite w, int address) =>
    w.characteristicUUID == Endpoint.readFromMMR.uuid &&
    w.data[1] == (address >> 16) & 0xFF &&
    w.data[2] == (address >> 8) & 0xFF &&
    w.data[3] == address & 0xFF;

List<Uint8List> _tails(FakeBleTransport transport, Profile profile) => transport
    .writes
    .where(
      (w) =>
          w.characteristicUUID == Endpoint.frameWrite.uuid &&
          w.data.length == 8 &&
          w.data[0] == profile.steps.length,
    )
    .map((w) => w.data)
    .toList();

List<int> _tailOf(Profile profile) => [
  profile.steps.length,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
];

class _TailFailingTransport extends FakeBleTransport {
  int? failTailWithSteps;
  Completer<void>? headerGate;

  @override
  Future<void> write(
    String serviceUUID,
    String characteristicUUID,
    Uint8List data, {
    bool withResponse = true,
    Duration? timeout,
  }) async {
    final gate = headerGate;
    if (gate != null && characteristicUUID == Endpoint.headerWrite.uuid) {
      headerGate = null;
      await gate.future;
    }
    final failing = failTailWithSteps;
    if (failing != null &&
        characteristicUUID == Endpoint.frameWrite.uuid &&
        data.length == 8 &&
        data[0] == failing) {
      throw StateError('tail write failed');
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

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Future<void> _sendRawWrite(Bengle bengle, Endpoint endpoint, List<int> data) {
  bengle.sendRawMessage(
    De1RawMessage(
      type: De1RawMessageType.request,
      operation: De1RawOperationType.write,
      characteristicUUID: endpoint.uuid,
      payload: _hex(data),
    ),
  );
  return pumpEventQueue();
}

Future<(Bengle, FakeBleTransport)> _connectBengle([
  FakeBleTransport? fake,
]) async {
  final transport = (fake ?? FakeBleTransport())..curveShaperProbeFlags = 0x02;
  addTearDown(transport.dispose);
  transport.queuePaletteHydrationResponses();
  transport.queueOnConnectResponses(v13Model: _bengleModel);
  final bengle = Bengle(transport: transport);
  await bengle.onConnect();
  await transport.completeStepShaperConnectRead();
  return (bengle, transport);
}

Future<(UnifiedDe1, FakeBleTransport)> _connectDe1({required int model}) async {
  final transport = FakeBleTransport()..curveShaperProbeFlags = 0x02;
  addTearDown(transport.dispose);
  final de1 = UnifiedDe1(transport: transport);
  transport.queueOnConnectResponses(v13Model: model);
  await de1.onConnect();
  if (de1.isBengle) await transport.completeStepShaperConnectRead();
  return (de1, transport);
}

void main() {
  group('shot tail frame byte 2', () {
    for (final key in [null, true, false]) {
      test('a Bengle writes tail byte 2 = 0 and the Step Shaper block for '
          'the old de1_emulation key $key', () async {
        final (bengle, transport) = await _connectBengle();
        transport.writes.clear();
        final profile = _fromJsonWith(
          oldDe1EmulationKey: key,
          stepShaper: _stepShaper(),
        );

        await bengle.setProfile(profile);

        expect(_tails(transport, profile), [_tailOf(profile)]);
        expect(_blockSlotsWritten(transport), _blockSlots);
      });

      test('a Bengle writes tail byte 2 = 0 and zero MaxTotalVolume without '
          'Step Shaper for the old de1_emulation key $key', () async {
        final (bengle, transport) = await _connectBengle();
        transport.writes.clear();
        final profile = _fromJsonWith(oldDe1EmulationKey: key);

        await bengle.setProfile(profile);

        expect(_tails(transport, profile), [_tailOf(profile)]);
        expect(_blockSlotsWritten(transport), isEmpty);
      });
    }

    for (final (label, model) in [
      ('a stock DE1', 1),
      ('a DE1 device on Bengle hardware', _bengleModel),
    ]) {
      test('$label writes tail byte 2 = 0 for the old key true', () async {
        final (de1, transport) = await _connectDe1(model: model);
        transport.writes.clear();
        final profile = _fromJsonWith(oldDe1EmulationKey: true);

        await de1.setProfile(profile);

        expect(_tails(transport, profile), [_tailOf(profile)]);
      });
    }

    test('the old key does not upload the profile again', () async {
      final (bengle, transport) = await _connectBengle();
      transport.writes.clear();

      await bengle.setProfile(_profile);
      await bengle.setProfile(_fromJsonWith(oldDe1EmulationKey: true));

      expect(_tails(transport, _profile), hasLength(1));
    });
  });

  group('profile upload after an unusual profile write', () {
    test('a failed tail write after a good header write leaves no uploaded '
        'profile', () async {
      final transport = _TailFailingTransport()..curveShaperProbeFlags = 0x02;
      final (bengle, _) = await _connectBengle(transport);
      await bengle.setProfile(_profile);

      const other = Profile(
        version: '2',
        title: 'other',
        notes: '',
        author: 'test',
        beverageType: BeverageType.espresso,
        steps: [
          ProfileStepPressure(
            name: 'only',
            pressure: 8.0,
            seconds: 25,
            temperature: 93,
            sensor: TemperatureSensor.coffee,
            transition: TransitionType.fast,
            volume: 0,
          ),
        ],
        targetVolumeCountStart: 0,
        tankTemperature: 0,
      );
      transport.failTailWithSteps = other.steps.length;
      transport.writes.clear();

      await expectLater(bengle.setProfile(other), throwsA(isA<StateError>()));

      expect(
        transport.writes.where(
          (w) => w.characteristicUUID == Endpoint.headerWrite.uuid,
        ),
        hasLength(1),
      );
      transport.failTailWithSteps = null;
      transport.writes.clear();
      await bengle.setProfile(other);
      expect(_tails(transport, other), [_tailOf(other)]);
    });

    for (final endpoint in [Endpoint.frameWrite, Endpoint.headerWrite]) {
      test('a raw ${endpoint.name} write makes a reselect upload the profile '
          'again', () async {
        final (bengle, transport) = await _connectBengle();
        await bengle.setProfile(_profile);
        transport.writes.clear();

        await _sendRawWrite(bengle, endpoint, _tailOf(_profile));
        expect(
          transport.writes.where(
            (w) =>
                w.characteristicUUID == endpoint.uuid &&
                _hex(w.data) == _hex(_tailOf(_profile)),
          ),
          hasLength(1),
        );

        transport.writes.clear();
        await bengle.setProfile(_profile);

        expect(_tails(transport, _profile), [_tailOf(_profile)]);
      });
    }

    test('a raw tail write during an upload makes a reselect upload the '
        'profile again', () async {
      final transport = _TailFailingTransport()..curveShaperProbeFlags = 0x02;
      final (bengle, _) = await _connectBengle(transport);
      final gate = transport.headerGate = Completer<void>();

      final upload = bengle.setProfile(_profile);
      await pumpEventQueue();
      await _sendRawWrite(bengle, Endpoint.frameWrite, _tailOf(_profile));
      gate.complete();
      await upload;

      transport.writes.clear();
      await bengle.setProfile(_profile);
      expect(_tails(transport, _profile), [_tailOf(_profile)]);
    });

    test('a raw write to another characteristic skips the reselect '
        'upload', () async {
      final (bengle, transport) = await _connectBengle();
      await bengle.setProfile(_profile);

      await _sendRawWrite(bengle, Endpoint.requestedState, [0x02]);
      transport.writes.clear();
      await bengle.setProfile(_profile);

      expect(_tails(transport, _profile), isEmpty);
    });
  });

  group('connect', () {
    test('a Bengle reads FeatureCaps once, for Piston Purge only, and '
        'gates no DE1 emulation on bit 0', () async {
      final (bengle, transport) = await _connectBengle();
      expect(
        transport.writes.where((w) => _isMmrReadOf(w, _featureCapsAddress)),
        hasLength(1),
      );
      expect(
        bengle.machineInfo.extra.containsKey('de1EmulationSupported'),
        isFalse,
      );
      expect(bengle.pistonPurgeSupported, isFalse);
    });

    test('a DE1 does not read the FeatureCaps register', () async {
      final (de1, transport) = await _connectDe1(model: 1);
      expect(
        transport.writes.where((w) => _isMmrReadOf(w, _featureCapsAddress)),
        isEmpty,
      );
      expect(
        de1.machineInfo.extra.containsKey('de1EmulationSupported'),
        isFalse,
      );
    });

    test('a simulated Bengle reports no support key', () {
      expect(
        MockBengle().machineInfo.extra.containsKey('de1EmulationSupported'),
        isFalse,
      );
    });
  });
}
