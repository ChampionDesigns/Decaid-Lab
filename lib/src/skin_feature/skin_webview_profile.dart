import 'dart:io';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:reaprime/src/services/storage/data_folder_move.dart';

const webView2FolderName = 'WebView2';
const windowsLegacyExecutableNames = ['Decide.exe', 'Decaid-Lab.exe'];

List<DataFolderMove> webView2ProfileMoves({
  required String executableDirectory,
  required String supportDirectory,
  RenameDirectory renameDirectory = defaultRenameDirectory,
}) => [
  for (final name in windowsLegacyExecutableNames)
    DataFolderMove(
      from: p.join(executableDirectory, '$name.WebView2'),
      to: p.join(supportDirectory, webView2FolderName),
      renameDirectory: renameDirectory,
    ),
];

class WebView2Profile {
  const WebView2Profile({required this.userDataFolder, required this.report});

  final String userDataFolder;
  final DataFolderMoveReport report;
}

Future<WebView2Profile> prepareWebView2Profile({
  required String executableDirectory,
  required String supportDirectory,
  RenameDirectory renameDirectory = defaultRenameDirectory,
}) async {
  final report = await moveDataFolders(
    webView2ProfileMoves(
      executableDirectory: executableDirectory,
      supportDirectory: supportDirectory,
      renameDirectory: renameDirectory,
    ),
  );
  return WebView2Profile(
    userDataFolder:
        report.failedMove?.from ?? p.join(supportDirectory, webView2FolderName),
    report: report,
  );
}

typedef CreateWebViewEnvironment = Future<WebViewEnvironment> Function(
  String userDataFolder,
);

Future<WebViewEnvironment> _createWebViewEnvironment(String userDataFolder) =>
    WebViewEnvironment.create(
      settings: WebViewEnvironmentSettings(userDataFolder: userDataFolder),
    );

class SkinWebViewProfile {
  SkinWebViewProfile({
    required this.userDataFolder,
    this.createEnvironment = _createWebViewEnvironment,
  });

  static final _log = Logger('SkinWebViewProfile');

  final String? userDataFolder;
  final CreateWebViewEnvironment createEnvironment;
  Future<WebViewEnvironment?>? _environment;

  Future<WebViewEnvironment?> environment() => _environment ??= _create();

  Future<WebViewEnvironment?> _create() async {
    final folder = userDataFolder;
    if (folder == null) return null;
    try {
      final environment = await createEnvironment(folder);
      _log.info('WebView2 user data folder: $folder');
      return environment;
    } catch (e, st) {
      _log.warning(
        'Could not create the WebView2 environment in $folder; '
        'using the default user data folder',
        e,
        st,
      );
      return null;
    }
  }
}

Future<SkinWebViewProfile> prepareSkinWebViewProfile({
  required Future<String> Function() supportDirectory,
  required void Function(String line) log,
}) async {
  if (!Platform.isWindows) return SkinWebViewProfile(userDataFolder: null);
  final profile = await prepareWebView2Profile(
    executableDirectory: p.dirname(Platform.resolvedExecutable),
    supportDirectory: await supportDirectory(),
  );
  profile.report.logLines.forEach(log);
  if (profile.report.failedMove case final failed?) {
    log(
      'could not move the WebView2 profile ${failed.from}; '
      'the skin keeps using it',
    );
  }
  return SkinWebViewProfile(userDataFolder: profile.userDataFolder);
}
