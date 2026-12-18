import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/presence_controller.dart';
import 'package:reaprime/src/services/android_updater.dart';
import 'package:reaprime/src/services/apk_installer.dart';
import 'package:reaprime/src/services/app_update_state.dart';
import 'package:reaprime/src/services/update_check_service.dart';
import 'package:reaprime/src/settings/settings_controller.dart';
import 'package:reaprime/src/settings/settings_view.dart';
import 'package:reaprime/src/settings/update_dialog.dart';
import 'package:reaprime/src/webui_support/webui_storage.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import 'mock_de1_controller.dart';
import 'mock_settings_service.dart';

const combinedUpdateApkBytes = [7, 7, 7, 7];
const _frameStep = Duration(milliseconds: 50);
const _framesPerSettle = 6;
const _syntheticWaitLimit = Duration(seconds: 60);

Future<FileStat> _preparedFixtureStat(String path) =>
    Future<FileStat>.value(File(path).statSync());

final _release = UpdateInfo(
  version: '99.0.0',
  downloadUrl: 'https://example.test/update.apk',
  releaseNotes: 'Changes',
  isPrerelease: false,
  tagName: 'v99.0.0',
);

class CombinedUpdateInstaller extends ApkInstaller {
  CombinedUpdateInstaller() : super(platformIsAndroid: true);

  bool allowed = false;
  bool cancelPermission = false;
  int requests = 0;
  int installations = 0;
  int validations = 0;
  Completer<bool>? validation;
  Completer<void>? _permission;

  Completer<void> get permission => _permission ??= Completer<void>();

  set permission(Completer<void> pending) => _permission = pending;

  @override
  Future<bool> isValidApk(String path) async {
    validations++;
    if (validation case final pending?) return pending.future;
    return true;
  }

  @override
  Future<bool> canInstallPackages() async => allowed;

  @override
  Future<void> requestInstallPermission() async {
    requests++;
    await permission.future;
    if (cancelPermission) {
      throw PlatformException(code: 'PERMISSION_CANCELLED');
    }
  }

  @override
  Future<bool> installApk(String path) async {
    installations++;
    return true;
  }
}

class CombinedUpdateUpdater extends AndroidUpdater {
  CombinedUpdateUpdater(this.apkPath, CombinedUpdateInstaller installer)
    : super(
        owner: 'test',
        repo: 'test',
        apkInstaller: installer,
        platformIsAndroid: true,
      );

  final String apkPath;
  int checks = 0;
  int downloads = 0;
  bool cacheWritten = false;
  Completer<void>? _download;
  Duration completionDelay = Duration.zero;
  void Function(double)? progress;

  Completer<void> get download => _download ??= Completer<void>();

  @override
  Future<UpdateInfo?> checkForUpdate(
    String currentVersion, {
    UpdateChannel channel = UpdateChannel.stable,
  }) async {
    checks++;
    return _release;
  }

  @override
  Future<String> downloadUpdate(
    UpdateInfo update, {
    Function(double)? onProgress,
    Directory? cacheDir,
  }) async {
    downloads++;
    progress = onProgress;
    await download.future;
    if (completionDelay > Duration.zero) {
      final completion = Completer<void>();
      Timer(completionDelay, completion.complete);
      await completion.future;
    }
    File(apkPath).writeAsBytesSync(combinedUpdateApkBytes);
    cacheWritten = true;
    return apkPath;
  }
}

class _OfflineStorage extends WebUIStorage {
  _OfflineStorage(super.settingsController);

  @override
  Future<void> downloadRemoteSkins() async {}
}

final class CombinedUpdateHarness {
  late Directory directory;
  late String apkPath;
  late MockSettingsService preferences;
  late SettingsController settings;
  late PresenceController presence;
  late WebUIStorage storage;
  late CombinedUpdateInstaller installer;
  late CombinedUpdateUpdater updater;
  late UpdateCheckService service;
  late GlobalKey<NavigatorState> navigator;
  Route<void>? settingsRoute;

  Future<void> setUp() async {
    directory = Directory.systemTemp.createTempSync('combined-update-');
    apkPath = '${directory.path}/update.apk';
    File(apkPath).writeAsBytesSync(const [1, 2, 3]);
    preferences = MockSettingsService();
    settings = SettingsController(preferences);
    await settings.loadSettings();
    presence = PresenceController(
      de1Controller: MockDe1Controller(controller: DeviceController(const [])),
      settingsController: settings,
    );
    storage = _OfflineStorage(settings);
    installer = CombinedUpdateInstaller();
    updater = CombinedUpdateUpdater(apkPath, installer);
    service = UpdateCheckService(
      settingsService: preferences,
      webUIStorage: storage,
      updater: updater,
      platformIsAndroid: true,
      platformIsMacOS: false,
      externallyManaged: false,
    );
    navigator = GlobalKey<NavigatorState>();
    settingsRoute = null;
    await service.checkForUpdate();
  }

  void tearDown() {
    service.dispose();
    presence.dispose();
    settings.dispose();
    if (!updater.download.isCompleted) updater.download.complete();
    directory.deleteSync(recursive: true);
  }

  void scenario(
    String description,
    Future<void> Function(WidgetTester tester) body,
  ) {
    testWidgets(description, (tester) async {
      await IOOverrides.runZoned(
        () => body(tester),
        stat: _preparedFixtureStat,
      );
    });
  }

  Future<void> settle(WidgetTester tester) async {
    for (var frame = 0; frame < _framesPerSettle; frame++) {
      await tester.pump();
      await tester.pump(_frameStep);
    }
  }

  Future<void> waitFor(
    WidgetTester tester,
    bool Function() done, {
    String reason = 'the expected state',
  }) async {
    final startedAt = tester.binding.clock.now();
    while (!done()) {
      final waited = tester.binding.clock.now().difference(startedAt);
      if (waited > _syntheticWaitLimit) {
        fail(
          'Timed out after $waited of synthetic fake time waiting for $reason',
        );
      }
      await tester.pump();
      await tester.pump(_frameStep);
    }
    await settle(tester);
  }

  Future<void> pumpApp(WidgetTester tester) async {
    await tester.pumpWidget(
      ShadApp(
        navigatorKey: navigator,
        builder: (_, child) => ScaffoldMessenger(child: child!),
        initialRoute: '/',
        onGenerateRoute: (route) {
          final created = MaterialPageRoute<void>(
            settings: route,
            builder: (context) => switch (route.name) {
              SettingsView.routeName => SettingsView(
                controller: settings,
                presenceController: presence,
                updateCheckService: service,
                webUIStorage: storage,
                updateVersion: route.arguments as String?,
              ),
              _ => const Scaffold(body: Text('Dashboard')),
            },
          );
          if (route.name == SettingsView.routeName) settingsRoute = created;
          return created;
        },
      ),
    );
    await settle(tester);
  }

  Future<void> openUpdater(WidgetTester tester) async {
    unawaited(
      SettingsView.openUpdate(navigator.currentState!, _release.version),
    );
    await waitFor(
      tester,
      () => find.byType(UpdateDialog).evaluate().isNotEmpty,
      reason: 'the updater dialog',
    );
  }

  Future<void> downloadApk(WidgetTester tester) async {
    await tester.tap(find.text('Download'));
    await waitFor(
      tester,
      () => updater.downloads == 1 && updater.progress != null,
      reason: 'the single download to start with progress',
    );
    updater.progress!(0.42);
    await settle(tester);
  }

  Future<void> finishDownload(WidgetTester tester) async {
    if (!updater.download.isCompleted) updater.download.complete();
    await waitFor(
      tester,
      () => updater.cacheWritten,
      reason: 'the transfer to write its cache file',
    );
    await waitFor(
      tester,
      () => find.text('Install').evaluate().isNotEmpty,
      reason: 'the Install action once the transfer completes',
    );
  }

  Future<void> tapInstall(WidgetTester tester, {bool Function()? done}) async {
    await tester.tap(find.text('Install'));
    await waitFor(
      tester,
      done ??
          () =>
              installer.installations > 0 ||
              service.currentState.phase != AppUpdatePhase.installing,
      reason: 'the installation attempt to start',
    );
  }
}
