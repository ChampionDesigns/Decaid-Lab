import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/main.dart' as app;
import 'package:reaprime/src/services/app_update_state.dart';
import 'package:reaprime/src/settings/settings_view.dart';
import 'package:reaprime/src/settings/update_dialog.dart';

import '../helpers/combined_update_harness.dart';

void main() {
  final h = CombinedUpdateHarness();

  setUp(h.setUp);
  tearDown(h.tearDown);

  h.scenario('a granted permission launches the cached installer once', (
    tester,
  ) async {
    await h.pumpApp(tester);
    await h.openUpdater(tester);
    await h.downloadApk(tester);
    await h.finishDownload(tester);

    await tester.tap(find.text('Install'));
    await h.waitFor(tester, () => h.installer.requests == 1);
    expect(h.installer.requests, 1);
    expect(h.installer.installations, 0);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Cancel'))
          .onPressed,
      isNull,
    );

    h.service.onAppResumed();
    h.service.onAppResumed();
    await h.settle(tester);
    expect(h.installer.requests, 1);
    expect(h.installer.installations, 0);

    h.installer.allowed = true;
    h.installer.permission.complete();
    await h.waitFor(tester, () => h.installer.installations > 0);

    expect(h.installer.installations, 1);
    expect(h.updater.downloads, 1);
    expect(h.installer.requests, 1);
    expect(find.byType(UpdateDialog), findsNothing);
    expect(h.service.installationStarted, isFalse);
    expect(h.service.currentState.phase, AppUpdatePhase.available);

    h.service.onAppResumed();
    h.service.onAppResumed();
    await h.settle(tester);
    expect(h.installer.installations, 1);
    expect(h.updater.downloads, 1);
  });

  h.scenario('rapid Install taps during a pending permission launch once', (
    tester,
  ) async {
    await h.pumpApp(tester);
    await h.openUpdater(tester);
    await h.downloadApk(tester);
    await h.finishDownload(tester);

    await tester.tap(find.text('Install'));
    await tester.tap(find.text('Install'));
    await h.waitFor(tester, () => h.installer.requests == 1);
    await h.settle(tester);
    expect(h.installer.requests, 1);

    h.installer.allowed = true;
    h.installer.permission.complete();
    await h.waitFor(tester, () => h.installer.installations > 0);
    await h.settle(tester);

    expect(h.installer.installations, 1);
    expect(h.installer.requests, 1);
    expect(h.updater.downloads, 1);
  });

  h.scenario('denied permission is neutral and Retry never downloads again', (
    tester,
  ) async {
    await h.pumpApp(tester);
    await h.openUpdater(tester);
    await h.downloadApk(tester);
    await h.finishDownload(tester);

    await tester.tap(find.text('Install'));
    await h.waitFor(tester, () => h.installer.requests == 1);
    h.service.onAppResumed();
    await h.settle(tester);
    expect(h.installer.requests, 1);
    h.installer.permission.complete();
    await h.waitFor(tester, () => find.text('Retry').evaluate().isNotEmpty);

    expect(find.byType(UpdateDialog), findsOneWidget);
    final guidance = tester.widget<Text>(
      find.textContaining('Installation is not authorized'),
    );
    expect(guidance.style?.color, isNull);
    expect(find.textContaining("Couldn't"), findsNothing);
    expect(h.service.currentState.error, isNull);
    expect(h.installer.installations, 0);

    h.installer.permission = Completer<void>();
    await tester.tap(find.text('Retry'));
    await h.waitFor(tester, () => h.installer.requests == 2);
    h.installer.permission.complete();
    await h.waitFor(tester, () => find.text('Retry').evaluate().isNotEmpty);

    expect(h.installer.requests, 2);
    expect(h.installer.installations, 0);
    expect(h.updater.downloads, 1);
    expect(
      find.textContaining('Installation is not authorized'),
      findsOneWidget,
    );
  });

  h.scenario(
    'dismissing the updater dialog during a pending permission prevents a launch',
    (tester) async {
      await h.pumpApp(tester);
      await h.openUpdater(tester);
      await h.downloadApk(tester);
      await h.finishDownload(tester);

      await tester.tap(find.text('Install'));
      await h.waitFor(tester, () => h.installer.requests == 1);
      expect(h.installer.installations, 0);

      h.navigator.currentState!.pop();
      await h.settle(tester);
      expect(find.byType(UpdateDialog), findsNothing);

      h.installer.allowed = true;
      h.installer.permission.complete();
      await h.waitFor(
        tester,
        () => h.service.currentState.phase != AppUpdatePhase.installing,
      );

      expect(h.installer.installations, 0);
      expect(h.service.currentState.error, isNull);

      await h.openUpdater(tester);
      expect(find.text('Install'), findsOneWidget);
      expect(h.updater.downloads, 1);

      await h.tapInstall(tester);
      expect(h.installer.installations, 1);
      expect(h.updater.downloads, 1);
    },
  );

  h.scenario(
    'dismissing the updater dialog during validation prevents a launch',
    (tester) async {
      await h.pumpApp(tester);
      await h.openUpdater(tester);
      await h.downloadApk(tester);
      await h.finishDownload(tester);

      h.installer.validation = Completer<bool>();
      await tester.tap(find.text('Install'));
      await h.waitFor(tester, () => h.installer.validations == 1);
      expect(h.installer.requests, 0);
      expect(find.byType(UpdateDialog), findsOneWidget);

      h.navigator.currentState!.pop();
      await h.settle(tester);
      expect(find.byType(UpdateDialog), findsNothing);

      h.installer.allowed = true;
      h.installer.validation!.complete(true);
      await h.settle(tester);

      expect(h.installer.requests, 0);
      expect(h.installer.installations, 0);
      expect(h.service.currentState.error, isNull);

      h.installer.validation = null;
      await h.openUpdater(tester);
      expect(find.text('Install'), findsOneWidget);
      await h.tapInstall(tester);

      expect(h.installer.requests, 0);
      expect(h.installer.installations, 1);
      expect(h.updater.downloads, 1);
    },
  );

  h.scenario(
    'removing the Settings route during a pending permission prevents a launch',
    (tester) async {
      await h.pumpApp(tester);
      await h.openUpdater(tester);
      await h.downloadApk(tester);
      await h.finishDownload(tester);

      await tester.tap(find.text('Install'));
      await h.waitFor(tester, () => h.installer.requests == 1);
      expect(h.installer.installations, 0);
      expect(h.settingsRoute?.isActive, isTrue);

      unawaited(
        h.navigator.currentState!.pushNamedAndRemoveUntil('/', (_) => false),
      );
      await h.waitFor(
        tester,
        () => find.byType(SettingsView).evaluate().isEmpty,
      );

      expect(find.byType(SettingsView), findsNothing);
      expect(find.byType(UpdateDialog), findsNothing);
      expect(h.settingsRoute?.isActive, isFalse);

      h.installer.allowed = true;
      h.installer.permission.complete();
      await h.waitFor(
        tester,
        () => h.service.currentState.phase != AppUpdatePhase.installing,
      );

      expect(h.installer.installations, 0);
      expect(h.service.currentState.error, isNull);
      expect(h.updater.downloads, 1);
    },
  );

  h.scenario(
    'terminal cleanup cancels a pending native validation and its service',
    (tester) async {
      await h.pumpApp(tester);
      await h.openUpdater(tester);
      await h.downloadApk(tester);
      await h.finishDownload(tester);

      h.installer.validation = Completer<bool>();
      await tester.tap(find.text('Install'));
      await h.waitFor(tester, () => h.installer.validations == 1);
      expect(h.installer.requests, 0);

      final observer = app.AppLifecycleObserver(updateCheckService: h.service);
      observer.didChangeAppLifecycleState(AppLifecycleState.detached);
      await h.settle(tester);

      h.installer.allowed = true;
      h.installer.validation!.complete(true);
      await h.settle(tester);

      expect(h.installer.requests, 0);
      expect(h.installer.installations, 0);
      expect(h.updater.downloads, 1);
    },
  );

  h.scenario(
    'terminal cleanup cancels a pending permission launch and its service',
    (tester) async {
      await h.pumpApp(tester);
      await h.openUpdater(tester);
      await h.downloadApk(tester);
      await h.finishDownload(tester);

      final observer = app.AppLifecycleObserver(updateCheckService: h.service);
      addTearDown(observer.dispose);

      await tester.tap(find.text('Install'));
      await h.waitFor(tester, () => h.installer.requests == 1);
      expect(h.installer.installations, 0);

      observer.didChangeAppLifecycleState(AppLifecycleState.detached);
      await h.settle(tester);

      h.installer.allowed = true;
      h.installer.permission.complete();
      await h.settle(tester);

      expect(h.installer.requests, 1);
      expect(h.installer.installations, 0);
      expect(h.updater.downloads, 1);
    },
  );

  h.scenario(
    'a native permission cancellation keeps an explicit cached retry',
    (tester) async {
      await h.pumpApp(tester);
      await h.openUpdater(tester);
      await h.downloadApk(tester);
      await h.finishDownload(tester);

      h.installer.cancelPermission = true;
      await tester.tap(find.text('Install'));
      await h.waitFor(tester, () => h.installer.requests == 1);
      h.installer.permission.complete();
      await h.waitFor(tester, () => find.text('Install').evaluate().isNotEmpty);

      expect(find.byType(UpdateDialog), findsOneWidget);
      expect(find.text('Install'), findsOneWidget);
      expect(find.textContaining("Couldn't"), findsNothing);
      expect(h.service.currentState.error, isNull);
      expect(h.installer.installations, 0);

      h.service.onAppResumed();
      h.service.onAppResumed();
      await h.settle(tester);

      expect(h.installer.installations, 0);
      expect(find.text('Install'), findsOneWidget);

      h.installer.allowed = true;
      h.installer.cancelPermission = false;
      await h.tapInstall(tester);
      expect(h.installer.installations, 1);
      expect(h.updater.downloads, 1);
    },
  );
}
