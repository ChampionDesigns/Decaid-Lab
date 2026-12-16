import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/device/impl/bengle/bengle.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';

import '../../helpers/fake_ble_transport.dart';

Map<String, dynamic> _json(String name) =>
    jsonDecode(File('assets/defaultProfiles/$name').readAsStringSync())
        as Map<String, dynamic>;

Map<String, dynamic> _basketWith(void Function(Map<String, dynamic>) edit) {
  final json = _json('7g_basket.json');
  final steps = (json['steps'] as List).cast<Map<String, dynamic>>();
  edit(steps.last);
  return json;
}

final _cases = <String, Map<String, dynamic> Function()>{
  'pressure and flow only': () => _json('7g_basket.json'),
  'Lever (lever_classic_demo)': () => _json('lever_classic_demo.json'),
  'Power': () => _basketWith((s) {
    s['pump'] = 'power';
    s['power'] = 1500;
  }),
  'HOLD transition': () => _basketWith((s) => s['transition'] = 'hold'),
};

void main() {
  for (final MapEntry(key: label, value: build) in _cases.entries) {
    test(
      '$label with the old de1_emulation key true writes data[3] = 0',
      () async {
        final profile = Profile.fromJson(build()..['de1_emulation'] = true);
        expect(profile, Profile.fromJson(build()));
        expect(profile.toJson().containsKey('de1_emulation'), isFalse);

        final transport = FakeBleTransport();
        addTearDown(transport.dispose);
        transport.queuePaletteHydrationResponses();
        transport.queueOnConnectResponses(v13Model: 128, profileModeCaps: 0x7);
        final bengle = Bengle(transport: transport);
        await bengle.onConnect();
        transport.writes.clear();

        await bengle.setProfile(profile);

        final tails = transport.writes
            .where(
              (w) =>
                  w.characteristicUUID == Endpoint.frameWrite.uuid &&
                  w.data.length == 8 &&
                  w.data[0] == profile.steps.length,
            )
            .toList();
        expect(tails, hasLength(1));
        expect(tails.single.data[3], 0);
      },
    );
  }
}
