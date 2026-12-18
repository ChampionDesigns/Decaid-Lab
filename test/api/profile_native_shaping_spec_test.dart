import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

final YamlMap _spec =
    loadYaml(File('assets/api/rest_v1.yml').readAsStringSync()) as YamlMap;

YamlMap _schemas() => (_spec['components'] as YamlMap)['schemas'] as YamlMap;

YamlMap _resolve(YamlMap node) {
  final ref = node[r'$ref'];
  if (ref is! String) return node;
  return _schemas()[ref.split('/').last] as YamlMap;
}

YamlMap _workflowPutProfile() {
  final put = (_spec['paths'] as YamlMap)['/api/v1/workflow']['put'] as YamlMap;
  final body = _resolve(
    put['requestBody']['content']['application/json']['schema'] as YamlMap,
  );
  return _resolve((body['properties'] as YamlMap)['profile'] as YamlMap);
}

void main() {
  test('the PUT /workflow profile takes "step_shaper": null', () {
    final profile = _workflowPutProfile();
    final shaping = (profile['properties'] as YamlMap)['step_shaper'];

    expect(shaping['nullable'], isTrue);
    expect(shaping['allOf'], [
      {r'$ref': '#/components/schemas/StepShaper'},
    ]);
    expect(shaping, isNot(contains(r'$ref')));
    expect(shaping['description'], contains('`null` removes the block'));
  });

  test('the profile schema keeps the old key as a deprecated name of '
      'step_shaper', () {
    final profile = _workflowPutProfile();
    final old = (profile['properties'] as YamlMap)['native_shaping'];

    expect(old['deprecated'], isTrue);
    expect(old['allOf'], [
      {r'$ref': '#/components/schemas/StepShaper'},
    ]);
    expect(old['description'], contains('`step_shaper` wins'));
  });

  test('the machine schema keeps the old report key as a deprecated name of '
      'stepShaper', () {
    final machines = _schemas().values.whereType<YamlMap>().where(
      (schema) =>
          schema['properties'] is YamlMap &&
          (schema['properties'] as YamlMap).containsKey('stepShaper'),
    );

    expect(machines, hasLength(1));
    final properties = machines.single['properties'] as YamlMap;
    expect(
      properties['stepShaper'][r'$ref'],
      '#/components/schemas/StepShaperReport',
    );
    expect(properties['nativeShaping']['deprecated'], isTrue);
    expect(
      properties['nativeShaping']['description'],
      contains('`stepShaper` wins'),
    );
  });

  test('NativeShaping has the three new time keys at 0-5 s, default 0, '
      'version 2 only, and no ramp_factor', () {
    final schema = _schemas()['StepShaper'] as YamlMap;
    final properties = schema['properties'] as YamlMap;

    for (final key in [
      'pressure_filter_tau',
      'pressure_ramp_tau',
      'flow_ramp_tau',
    ]) {
      final property = properties[key] as YamlMap;
      expect(property['type'], 'number', reason: key);
      expect(property['minimum'], 0, reason: key);
      expect(property['maximum'], 5, reason: key);
      expect(property['default'], 0, reason: key);
      expect(property['description'], contains('step 0.02'), reason: key);
    }
    expect(properties.containsKey('ramp_factor'), isFalse);
    expect((properties['version'] as YamlMap)['enum'], [2]);
    expect((schema['example'] as YamlMap)['version'], 2);
    expect((schema['example'] as YamlMap).containsKey('ramp_factor'), isFalse);
    expect(schema['description'], contains('frame slots 21-24'));
    expect(schema['description'], contains('`ramp_factor` is refused'));
  });
}
