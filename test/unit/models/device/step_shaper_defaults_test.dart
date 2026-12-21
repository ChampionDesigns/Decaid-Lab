import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/data/step_shaper.dart';
import 'package:reaprime/src/models/device/step_shaper_defaults.dart';

import '../../../helpers/step_shaper_defaults_fixtures.dart';

void main() {
  group('StepShaperDefaults.fromRow', () {
    test('decodes the firmware default block with the reg 66 decoder', () {
      final defaults = StepShaperDefaults.fromRow(firmwareDefaultBlock);

      expect(defaults.supported, isTrue);
      expect(
        defaults.settings,
        StepShaper.fromBlockBytes(firmwareDefaultBlock),
      );
      final json = defaults.settings!.toJson();
      expect(json['flow_mode'], 'both');
      expect(json['pressure_mode'], 'both');
      expect(json['flow_tau'], 0.7);
      expect(json['pressure_tau'], 0.9);
      expect(json['pressure_ramp_tau'], 1.7);
      expect(json['pressure_filter_tau'], 0.8);
      expect(json['flow_ramp_tau'], 0.6);
      expect(json['pump_curve'], [
        {'pressure': 1.0, 'flow': 20.0},
        {'pressure': 1.5, 'flow': 18.5},
        {'pressure': 2.0, 'flow': 9.0},
        {'pressure': 2.5, 'flow': 7.4},
        {'pressure': 4.0, 'flow': 6.8},
        {'pressure': 6.5, 'flow': 5.8},
        {'pressure': 9.0, 'flow': 4.8},
        {'pressure': 11.9, 'flow': 3.8},
      ]);
    });

    test('decodes the zero block as settings with no points', () {
      final defaults = StepShaperDefaults.fromRow(zeroDefaultBlock);

      expect(defaults.supported, isTrue);
      expect(defaults.settings!.pumpCurve, isEmpty);
      expect(defaults.settings!.flowTau, 0);
    });

    test('reports an absent row (data byte 0 is 0) as unsupported', () {
      final defaults = StepShaperDefaults.fromRow(List<int>.filled(16, 0));

      expect(defaults.supported, isFalse);
      expect(defaults.settings, isNull);
    });

    for (final version in [1, 3, 0xFF]) {
      test('reports block version $version as unsupported', () {
        final row = [version, ...firmwareDefaultBlock.skip(1)];

        expect(StepShaperDefaults.fromRow(row).supported, isFalse);
      });
    }

    test('throws FormatException on a version 2 row that breaks the rules', () {
      final row = [...firmwareDefaultBlock]..[27] = 1;

      expect(() => StepShaperDefaults.fromRow(row), throwsFormatException);
    });

    test('throws FormatException on a short version 2 row', () {
      expect(
        () => StepShaperDefaults.fromRow(firmwareDefaultBlock.sublist(0, 16)),
        throwsFormatException,
      );
    });
  });
}
