import 'dart:io';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:reaprime/src/services/storage/data_folder_move.dart';
import 'package:reaprime/src/skin_feature/skin_webview_profile.dart';

void main() {
  late Directory root;
  late String exeDir;
  late String support;
  late String target;

  setUp(() {
    root = Directory.systemTemp.createTempSync('webview2_profile_test');
    exeDir = p.join(root.path, 'app');
    support = p.join(root.path, 'support');
    target = p.join(support, 'WebView2');
    Directory(exeDir).createSync();
  });

  tearDown(() => root.deleteSync(recursive: true));

  Directory legacy(String exeName) =>
      Directory(p.join(exeDir, '$exeName.WebView2'));

  void seed(Directory directory, String name) {
    directory.createSync(recursive: true);
    File(p.join(directory.path, name)).writeAsStringSync(name);
  }

  group('webView2ProfileMoves', () {
    test('moves Decide.exe first, then Decaid-Lab.exe, into WebView2', () {
      final moves = webView2ProfileMoves(
        executableDirectory: exeDir,
        supportDirectory: support,
      );

      expect(moves.map((move) => move.from), [
        p.join(exeDir, 'Decide.exe.WebView2'),
        p.join(exeDir, 'Decaid-Lab.exe.WebView2'),
      ]);
      expect(moves.map((move) => move.to), everyElement(target));
    });
  });

  group('prepareWebView2Profile', () {
    Future<WebView2Profile> prepare({
      RenameDirectory renameDirectory = defaultRenameDirectory,
    }) => prepareWebView2Profile(
      executableDirectory: exeDir,
      supportDirectory: support,
      renameDirectory: renameDirectory,
    );

    test('nothing to move: uses WebView2 under support', () async {
      final profile = await prepare();

      expect(profile.userDataFolder, target);
      expect(profile.report.logLines, isEmpty);
    });

    test('moves the Decide.exe profile into WebView2', () async {
      seed(legacy('Decide.exe'), 'Local State');

      final profile = await prepare();

      expect(profile.userDataFolder, target);
      expect(File(p.join(target, 'Local State')).existsSync(), isTrue);
      expect(legacy('Decide.exe').existsSync(), isFalse);
      expect(profile.report.logLines, hasLength(1));
    });

    test('moves the Decaid-Lab.exe profile when no Decide.exe one', () async {
      seed(legacy('Decaid-Lab.exe'), 'Local State');

      final profile = await prepare();

      expect(profile.userDataFolder, target);
      expect(File(p.join(target, 'Local State')).existsSync(), isTrue);
      expect(legacy('Decaid-Lab.exe').existsSync(), isFalse);
    });

    test(
      'both legacy profiles: Decide.exe moves, Decaid-Lab.exe stays',
      () async {
        seed(legacy('Decide.exe'), 'decide');
        seed(legacy('Decaid-Lab.exe'), 'lab');

        final profile = await prepare();

        expect(profile.userDataFolder, target);
        expect(File(p.join(target, 'decide')).existsSync(), isTrue);
        expect(File(p.join(target, 'lab')).existsSync(), isFalse);
        expect(
          File(p.join(legacy('Decaid-Lab.exe').path, 'lab')).existsSync(),
          isTrue,
        );
        expect(profile.report.logLines, hasLength(2));
      },
    );

    test('WebView2 holds data: nothing moves, nothing is deleted', () async {
      seed(Directory(target), 'current');
      seed(legacy('Decide.exe'), 'decide');

      final profile = await prepare();

      expect(profile.userDataFolder, target);
      expect(File(p.join(target, 'current')).existsSync(), isTrue);
      expect(File(p.join(target, 'decide')).existsSync(), isFalse);
      expect(
        File(p.join(legacy('Decide.exe').path, 'decide')).existsSync(),
        isTrue,
      );
    });

    test('empty WebView2 folder: the legacy profile moves into it', () async {
      Directory(target).createSync(recursive: true);
      seed(legacy('Decide.exe'), 'decide');

      final profile = await prepare();

      expect(profile.userDataFolder, target);
      expect(File(p.join(target, 'decide')).existsSync(), isTrue);
    });

    test(
      'move fails: uses the legacy profile, writes nothing to WebView2',
      () async {
        seed(legacy('Decide.exe'), 'decide');

        final profile = await prepare(
          renameDirectory: (_, _) async =>
              throw const FileSystemException('locked'),
        );

        expect(profile.userDataFolder, legacy('Decide.exe').path);
        expect(profile.report.failed, isTrue);
        expect(Directory(target).existsSync(), isFalse);
        expect(
          File(p.join(legacy('Decide.exe').path, 'decide')).existsSync(),
          isTrue,
        );
      },
    );
  });

  group('SkinWebViewProfile', () {
    test('no user data folder: no environment, create is not called', () async {
      var calls = 0;
      final profile = SkinWebViewProfile(
        userDataFolder: null,
        createEnvironment: (_) async {
          calls++;
          throw StateError('unexpected');
        },
      );

      expect(await profile.environment(), isNull);
      expect(calls, 0);
    });

    test('creates one environment with the user data folder', () async {
      final folders = <String>[];
      final environment = _environment();
      final profile = SkinWebViewProfile(
        userDataFolder: target,
        createEnvironment: (folder) async {
          folders.add(folder);
          return environment;
        },
      );

      expect(await profile.environment(), same(environment));
      expect(await profile.environment(), same(environment));
      expect(folders, [target]);
    });

    test('create fails: no environment, the skin uses the default', () async {
      final profile = SkinWebViewProfile(
        userDataFolder: target,
        createEnvironment: (_) async => throw Exception('no runtime'),
      );

      expect(await profile.environment(), isNull);
    });
  });
}

WebViewEnvironment _environment() =>
    WebViewEnvironment.fromPlatform(platform: _Environment());

class _Environment extends PlatformWebViewEnvironment {
  _Environment()
    : super.implementation(const PlatformWebViewEnvironmentCreationParams());
}
