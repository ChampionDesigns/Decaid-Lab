import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

final YamlMap _spec =
    loadYaml(File('assets/api/rest_v1.yml').readAsStringSync()) as YamlMap;

YamlMap _schemas() => (_spec['components'] as YamlMap)['schemas'] as YamlMap;

YamlMap _schemaRef(String name) =>
    YamlMap.wrap({r'$ref': '#/components/schemas/$name'});

void main() {
  test('PaginatedShots items are ShotListItem', () {
    final paginated = _schemas()['PaginatedShots'] as YamlMap;
    final items = (paginated['properties'] as YamlMap)['items'] as YamlMap;

    expect(items['items'], _schemaRef('ShotListItem'));
  });

  test('ShotListItem extends ShotRecordSummary with three nullable '
      'measurement summaries', () {
    final schema = _schemas()['ShotListItem'] as YamlMap;
    final parts = schema['allOf'] as YamlList;

    expect(parts.first, _schemaRef('ShotRecordSummary'));
    final properties = (parts[1] as YamlMap)['properties'] as YamlMap;
    const expected = {
      'durationSeconds': (28.4, 'seconds'),
      'peakPressureBar': (9.1, 'bar'),
      'averageFlowMlPerSecond': (1.9, 'mL/s'),
    };
    expect(properties.keys.toSet(), expected.keys.toSet());
    for (final MapEntry(:key, value: (example, unit)) in expected.entries) {
      final property = properties[key] as YamlMap;
      expect(property['type'], 'number', reason: key);
      expect(property['nullable'], isTrue, reason: key);
      expect(property['example'], example, reason: key);
      expect(property['description'], contains(unit), reason: key);
    }
  });

  test('ShotListItem descriptions name the shot sample window', () {
    final schema = _schemas()['ShotListItem'] as YamlMap;
    final properties =
        ((schema['allOf'] as YamlList)[1] as YamlMap)['properties'] as YamlMap;

    expect(schema['description'], contains('espresso'));
    expect(schema['description'], contains('preinfusion'));
    expect(schema['description'], contains('pouring'));
    expect(
      (properties['averageFlowMlPerSecond'] as YamlMap)['description'],
      contains('0.2'),
    );
  });

  test('the latest-shot response keeps ShotRecordSummary', () {
    final latest =
        (_spec['paths'] as YamlMap)['/api/v1/shots/latest']['get'] as YamlMap;
    final schema =
        latest['responses']['200']['content']['application/json']['schema'];

    expect(schema, _schemaRef('ShotRecordSummary'));
  });
}
