import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/services/app_update_state.dart';
import 'package:reaprime/src/settings/settings_view.dart';
import 'package:reaprime/src/settings/update_dialog.dart';

import '../helpers/combined_update_harness.dart';

void main() {
  final h = CombinedUpdateHarness();

  setUp(h.setUp);
  tearDown(h.tearDown);

  h.scenario('View into Settings opens the shared updater without a download', (
    tester,
  ) async {
    await h.pumpApp(tester);
    expect(find.byType(UpdateDialog), findsNothing);

    await h.openUpdater(tester);

    expect(find.byType(SettingsView), findsOneWidget);
    expect(find.byType(UpdateDialog), findsOneWidget);
    expect(find.text('Version 99.0.0'), findsOneWidget);
    expect(h.updater.downloads, 0);
    expect(h.installer.installations, 0);
    expect(h.installer.requests, 0);
  });

  h.scenario('explicit Download transfers once and Install launches once', (
    tester,
  ) async {
    await h.pumpApp(tester);
    await h.openUpdater(tester);

    await h.downloadApk(tester);
    expect(h.updater.downloads, 1);
    expect(find.textContaining('42%'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      0.42,
    );
    await tester.tap(find.text('Download'));
    await h.settle(tester);
    expect(h.updater.downloads, 1);

    await h.finishDownload(tester);
    expect(h.installer.installations, 0);

    h.installer.allowed = true;
    await h.tapInstall(tester);

    expect(h.installer.installations, 1);
    expect(h.updater.downloads, 1);
    expect(find.byType(UpdateDialog), findsNothing);
    expect(find.textContaining('Update installation started'), findsOneWidget);
  });

  h.scenario('a dismissed download outlives Settings and rejoins as one', (
    tester,
  ) async {
    await h.pumpApp(tester);
    await h.openUpdater(tester);
    await h.downloadApk(tester);

    await tester.binding.handlePopRoute();
    await h.settle(tester);
    expect(find.byType(UpdateDialog), findsNothing);
    expect(h.service.currentState.phase, AppUpdatePhase.downloading);
    expect(h.updater.downloads, 1);

    await h.openUpdater(tester);
    expect(find.textContaining('42%'), findsOneWidget);
    expect(h.updater.downloads, 1);

    await h.finishDownload(tester);
    expect(find.text('Install'), findsOneWidget);
    expect(h.installer.installations, 0);
  });

  h.scenario(
    'a delayed transfer completion is awaited before Install is asserted',
    (tester) async {
      await h.pumpApp(tester);
      await h.openUpdater(tester);
      await h.downloadApk(tester);

      await tester.binding.handlePopRoute();
      await h.settle(tester);
      expect(find.byType(UpdateDialog), findsNothing);
      expect(h.service.currentState.phase, AppUpdatePhase.downloading);

      await h.openUpdater(tester);
      expect(find.textContaining('42%'), findsOneWidget);
      expect(h.updater.downloads, 1);

      h.updater.completionDelay = const Duration(seconds: 25);
      h.updater.download.complete();
      await tester.pump(const Duration(seconds: 3));
      expect(h.updater.cacheWritten, isFalse);
      expect(find.text('Install'), findsNothing);

      await h.finishDownload(tester);
      expect(h.updater.cacheWritten, isTrue);
      expect(File(h.apkPath).statSync().size, combinedUpdateApkBytes.length);
      expect(find.text('Install'), findsOneWidget);
      expect(h.service.currentState.phase, AppUpdatePhase.available);
      expect(h.installer.installations, 0);
    },
  );

  h.scenario('removing the updater routes keeps the shared service alive', (
    tester,
  ) async {
    await h.pumpApp(tester);
    await h.openUpdater(tester);
    await h.downloadApk(tester);
    await h.finishDownload(tester);

    unawaited(
      h.navigator.currentState!.pushNamedAndRemoveUntil('/', (_) => false),
    );
    await h.waitFor(tester, () => find.byType(SettingsView).evaluate().isEmpty);

    expect(find.byType(UpdateDialog), findsNothing);
    expect(h.service.currentState.phase, AppUpdatePhase.available);
    expect(h.service.downloadedPath, h.apkPath);

    await h.service.checkForUpdate();

    expect(h.updater.checks, 2);
    expect(h.service.currentState.phase, AppUpdatePhase.available);
  });

  h.scenario('repeated resume after a launch never relaunches the installer', (
    tester,
  ) async {
    await h.pumpApp(tester);
    await h.openUpdater(tester);
    await h.downloadApk(tester);
    await h.finishDownload(tester);
    h.installer.allowed = true;

    await h.tapInstall(tester);
    expect(h.installer.installations, 1);
    expect(find.byType(UpdateDialog), findsNothing);

    h.service.onAppResumed();
    h.service.onAppResumed();
    await h.settle(tester);
    expect(h.installer.installations, 1);

    await h.openUpdater(tester);
    expect(find.text('Install'), findsOneWidget);
    expect(h.installer.installations, 1);
    expect(h.updater.downloads, 1);

    await h.tapInstall(tester);
    expect(h.installer.installations, 2);
    expect(h.updater.downloads, 1);
  });

  h.scenario('an unauthorized remote install performs no local work', (
    tester,
  ) async {
    await h.pumpApp(tester);

    bool? approved;
    unawaited(
      h.service.requestRemoteInstall().then((value) => approved = value),
    );
    await h.waitFor(
      tester,
      () => approved != null,
      reason: 'the unauthorized remote request to be refused',
    );

    expect(approved, isFalse);
    expect(h.updater.downloads, 0);
    expect(h.installer.requests, 0);
    expect(h.installer.installations, 0);
    expect(h.service.currentState.phase, AppUpdatePhase.available);
    expect(h.service.currentState.error, isNull);
    expect(find.byType(UpdateDialog), findsNothing);
  });

  h.scenario('an authorized remote install keeps the automatic flow', (
    tester,
  ) async {
    h.installer.allowed = true;
    h.updater.download.complete();
    await h.pumpApp(tester);

    bool? approved;
    unawaited(
      h.service.requestRemoteInstall().then((value) => approved = value),
    );
    await h.waitFor(
      tester,
      () => approved != null && h.installer.installations == 1,
      reason: 'the authorized remote request to launch the installer',
    );

    expect(approved, isTrue);
    expect(h.updater.downloads, 1);
    expect(h.installer.installations, 1);
    expect(find.byType(UpdateDialog), findsNothing);
  });
}
