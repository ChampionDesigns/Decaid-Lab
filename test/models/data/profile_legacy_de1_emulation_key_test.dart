import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/import/parsers/profile_v2_parser.dart';
import 'package:reaprime/src/import/parsers/tcl_profile_parser.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/data/profile_hash.dart';

Map<String, dynamic> _bundledJson() =>
    jsonDecode(File('assets/defaultProfiles/7g_basket.json').readAsStringSync())
        as Map<String, dynamic>;

Map<String, dynamic> _bestPracticeJson() => jsonDecode(
  File('test/fixtures/de1app/profiles_v2/best_practice.json')
      .readAsStringSync(),
) as Map<String, dynamic>;

void main() {
  group('the old de1_emulation key', () {
    for (final value in [true, false, 1, 'true', null]) {
      test('fromJson ignores de1_emulation: $value', () {
        final plain = Profile.fromJson(_bundledJson());
        final withKey = Profile.fromJson(
          _bundledJson()..['de1_emulation'] = value,
        );

        expect(withKey, plain);
        expect(withKey.toJson().containsKey('de1_emulation'), isFalse);
        expect(
          ProfileHash.calculateProfileHash(withKey),
          ProfileHash.calculateProfileHash(plain),
        );
      });
    }

    test('a bundled profile keeps its hash and toJson bytes', () {
      final profile = Profile.fromJson(_bundledJson());
      expect(
        ProfileHash.calculateProfileHash(profile),
        'profile:1bec85b46616fd97e60e',
      );
      expect(
        sha256.convert(utf8.encode(jsonEncode(profile.toJson()))).toString(),
        '4b2a9cebcef999f3584e25fe22c9e5eaf55a7dd40d72bc11149247bacf169c5b',
      );
    });

    test('a profile with the old key true gets the hash of the plain '
        'profile', () {
      final flagged = Profile.fromJson(
        _bundledJson()..['de1_emulation'] = true,
      );
      expect(
        ProfileHash.calculateProfileHash(flagged),
        'profile:1bec85b46616fd97e60e',
      );
    });
  });

  group('import', () {
    test('a TCL profile imports without the key', () async {
      final content = await File(
        'test/fixtures/de1app/profiles/legacy_lever.tcl',
      ).readAsString();
      final profile = TclProfileParser.parse(content).profile;
      expect(profile.toJson().containsKey('de1_emulation'), isFalse);
    });

    test('a v2 JSON profile with de1_emulation true imports without it', () {
      final plain = ProfileV2Parser.parse(_bestPracticeJson()).profile;
      final flagged = ProfileV2Parser.parse(
        _bestPracticeJson()..['de1_emulation'] = true,
      ).profile;

      expect(flagged, plain);
      expect(flagged.toJson().containsKey('de1_emulation'), isFalse);
    });
  });
}
