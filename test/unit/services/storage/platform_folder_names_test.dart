import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/services/storage/data_folder_move.dart';

String? _lockedVersion(String lock, String package) => RegExp(
  '^  $package:\\n(?:    .*\\n)*?    version: "([^"]+)"',
  multiLine: true,
).firstMatch(lock)?.group(1);

bool _atLeast(String version, List<int> minimum) {
  final parts = version.split(RegExp(r'[.+-]')).take(3).map(int.parse).toList();
  for (var i = 0; i < minimum.length; i++) {
    if (parts[i] != minimum[i]) return parts[i] > minimum[i];
  }
  return true;
}

String? _rcValue(String rc, String key) =>
    RegExp('VALUE "$key", "([^"]*)"').firstMatch(rc)?.group(1);

String? _cmakeSet(String cmake, String name) => RegExp(
  '^set\\($name "([^"]*)"\\)',
  multiLine: true,
).firstMatch(cmake)?.group(1);

void main() {
  test('Runner.rc names the product Decaid Lab and keeps net.tadel', () {
    final rc = File('windows/runner/Runner.rc').readAsStringSync();

    expect(_rcValue(rc, 'ProductName'), 'Decaid Lab');
    expect(_rcValue(rc, 'CompanyName'), 'net.tadel');
    expect(_rcValue(rc, 'ProductName'), windowsProductName);
    expect(_rcValue(rc, 'CompanyName'), windowsCompanyName);
  });

  test('the Linux program is decaid-lab and the app id stays', () {
    final cmake = File('linux/CMakeLists.txt').readAsStringSync();

    expect(_cmakeSet(cmake, 'BINARY_NAME'), 'decaid-lab');
    expect(_cmakeSet(cmake, 'BINARY_NAME'), linuxBinaryName);
    expect(
      _cmakeSet(cmake, 'APPLICATION_ID'),
      'com.decentespresso.decaid-canary',
    );
    expect(_cmakeSet(cmake, 'APPLICATION_ID'), linuxApplicationId);
  });

  test('the AppImage starts the decaid-lab program', () {
    final appRun = File('linux/packaging/AppRun').readAsStringSync();

    expect(appRun, contains('/usr/lib/decaid-lab/decaid-lab'));
    expect(appRun, isNot(contains(linuxLegacyBinaryName)));
  });

  test('path_provider_linux finds the app id without GLib dev files', () {
    final lock = File('pubspec.lock').readAsStringSync();
    final version = _lockedVersion(lock, 'path_provider_linux');

    expect(version, isNotNull);
    expect(
      _atLeast(version!, const [2, 2, 2]),
      isTrue,
      reason:
          'path_provider_linux $version opens libgio-2.0.so; '
          '2.2.2 opens libgio-2.0.so.0',
    );
  });
}
