import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider_windows/path_provider_windows.dart';

const windowsCompanyName = 'net.tadel';
const windowsLegacyProductName = 'Decide';
const windowsProductName = 'Decaid Lab';
const linuxApplicationId = 'com.decentespresso.decaid-canary';
const linuxLegacyBinaryName = 'decaid-canary';
const linuxBinaryName = 'decaid-lab';
const windowsRoamingAppDataFolderId = '{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}';
const windowsLocalAppDataFolderId = '{F1B32785-6FBA-4FCF-9D55-7B8E7F157091}';

typedef RenameDirectory = Future<void> Function(Directory source, String to);
typedef SourceInUse = Future<bool> Function();
typedef ProcessExecutables = Future<List<String>> Function();

Future<void> defaultRenameDirectory(Directory source, String to) async {
  await source.rename(to);
}

enum DataFolderMoveOutcome { nothingToMove, moved, keptBoth, failed }

class DataFolderMove {
  const DataFolderMove({
    required this.from,
    required this.to,
    this.renameDirectory = defaultRenameDirectory,
    this.sourceInUse,
  });

  final String from;
  final String to;
  final RenameDirectory renameDirectory;
  final SourceInUse? sourceInUse;

  Future<DataFolderMoveOutcome> run() async {
    final source = Directory(from);
    final target = Directory(to);
    try {
      if (!await source.exists() || await _isEmpty(source)) {
        return DataFolderMoveOutcome.nothingToMove;
      }
      if (await sourceInUse?.call() ?? false) {
        return DataFolderMoveOutcome.failed;
      }
      if (await target.exists()) {
        if (!await _isEmpty(target)) return DataFolderMoveOutcome.keptBoth;
        await target.delete();
      } else {
        await target.parent.create(recursive: true);
      }
      await renameDirectory(source, to);
      return DataFolderMoveOutcome.moved;
    } on FileSystemException {
      return DataFolderMoveOutcome.failed;
    }
  }

  static Future<bool> _isEmpty(Directory directory) => directory.list().isEmpty;
}

class DataFolderMoveReport {
  const DataFolderMoveReport(this.results);

  final List<(DataFolderMove, DataFolderMoveOutcome)> results;

  DataFolderMove? get failedMove {
    for (final (move, outcome) in results) {
      if (outcome == DataFolderMoveOutcome.failed) return move;
    }
    return null;
  }

  bool get failed => failedMove != null;

  List<String> get logLines => [
    for (final (move, outcome) in results)
      if (outcome == DataFolderMoveOutcome.moved)
        'moved data folder ${move.from} to ${move.to}'
      else if (outcome == DataFolderMoveOutcome.keptBoth)
        'both data folders hold data; using ${move.to}, '
            'left ${move.from} in place',
  ];
}

Future<DataFolderMoveReport> moveDataFolders(List<DataFolderMove> moves) async {
  final results = <(DataFolderMove, DataFolderMoveOutcome)>[];
  for (final move in moves) {
    final outcome = await move.run();
    results.add((move, outcome));
    if (outcome == DataFolderMoveOutcome.failed) break;
  }
  return DataFolderMoveReport(results);
}

List<DataFolderMove> windowsDataFolderMoves(
  Map<String, String> environment, {
  RenameDirectory renameDirectory = defaultRenameDirectory,
}) => [
  for (final variable in const ['APPDATA', 'LOCALAPPDATA'])
    if (environment[variable] case final root? when root.isNotEmpty)
      DataFolderMove(
        from: p.join(root, windowsCompanyName, windowsLegacyProductName),
        to: p.join(root, windowsCompanyName, windowsProductName),
        renameDirectory: renameDirectory,
      ),
];

Future<List<String>> linuxProcessExecutables({
  String procRoot = '/proc',
}) async {
  final executables = <String>[];
  try {
    await for (final entry in Directory(procRoot).list(followLinks: false)) {
      if (int.tryParse(p.basename(entry.path)) == null) continue;
      try {
        executables.add(await Link(p.join(entry.path, 'exe')).target());
      } on FileSystemException {
        continue;
      }
    }
  } on FileSystemException {
    return executables;
  }
  return executables;
}

bool isLinuxLegacyProcess(String executable) {
  final name = p.basename(executable);
  return name == linuxLegacyBinaryName ||
      name == '$linuxLegacyBinaryName (deleted)';
}

List<DataFolderMove> linuxDataFolderMoves(
  Map<String, String> environment, {
  RenameDirectory renameDirectory = defaultRenameDirectory,
  ProcessExecutables processExecutables = linuxProcessExecutables,
}) {
  final dataHome = _xdgDataHome(environment);
  if (dataHome == null) return const [];
  return [
    DataFolderMove(
      from: p.join(dataHome, linuxLegacyBinaryName),
      to: p.join(dataHome, linuxApplicationId),
      renameDirectory: renameDirectory,
      sourceInUse: () async =>
          (await processExecutables()).any(isLinuxLegacyProcess),
    ),
  ];
}

String? _xdgDataHome(Map<String, String> environment) {
  final dataHome = environment['XDG_DATA_HOME'];
  if (dataHome != null && dataHome.isNotEmpty) return dataHome;
  final home = environment['HOME'];
  if (home == null || home.isEmpty) return null;
  return p.join(home, '.local', 'share');
}

typedef KnownFolderPath = Future<String?> Function(String folderId);

Future<Map<String, String>> windowsKnownFolderRoots({
  KnownFolderPath? getPath,
}) async {
  final path = getPath ?? PathProviderWindows().getPath;
  Future<String?> read(String folderId) async {
    try {
      return await path(folderId);
    } catch (_) {
      return null;
    }
  }

  final roaming = await read(windowsRoamingAppDataFolderId);
  final local = await read(windowsLocalAppDataFolderId);
  return {'APPDATA': ?roaming, 'LOCALAPPDATA': ?local};
}

Future<List<DataFolderMove>> dataFolderMovesForThisPlatform() async {
  if (Platform.isWindows) {
    return windowsDataFolderMoves(await windowsKnownFolderRoots());
  }
  if (Platform.isLinux) return linuxDataFolderMoves(Platform.environment);
  return const [];
}

Future<DataFolderMoveReport> prepareStartupStorage({
  required List<DataFolderMove> moves,
  required bool printStoragePaths,
  required Future<void> Function() initializePreferences,
  required Future<void> Function() printPaths,
}) async {
  final report = await moveDataFolders(moves);
  if (report.failed) return report;
  await initializePreferences();
  if (printStoragePaths) await printPaths();
  return report;
}
