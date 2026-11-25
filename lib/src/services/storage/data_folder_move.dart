import 'dart:io';

import 'package:path/path.dart' as p;

const windowsCompanyName = 'net.tadel';
const windowsLegacyProductName = 'Decide';
const windowsProductName = 'Decaid Lab';
const linuxApplicationId = 'com.decentespresso.decaid-canary';
const linuxLegacyBinaryName = 'decaid-canary';
const linuxBinaryName = 'decaid-lab';

typedef RenameDirectory = Future<void> Function(Directory source, String to);

Future<void> defaultRenameDirectory(Directory source, String to) async {
  await source.rename(to);
}

enum DataFolderMoveOutcome { nothingToMove, moved, keptBoth, failed }

class DataFolderMove {
  const DataFolderMove({
    required this.from,
    required this.to,
    this.renameDirectory = defaultRenameDirectory,
  });

  final String from;
  final String to;
  final RenameDirectory renameDirectory;

  Future<DataFolderMoveOutcome> run() async {
    final source = Directory(from);
    final target = Directory(to);
    try {
      if (!await source.exists() || await _isEmpty(source)) {
        return DataFolderMoveOutcome.nothingToMove;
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

List<DataFolderMove> linuxDataFolderMoves(
  Map<String, String> environment, {
  RenameDirectory renameDirectory = defaultRenameDirectory,
}) {
  final dataHome = _xdgDataHome(environment);
  if (dataHome == null) return const [];
  return [
    DataFolderMove(
      from: p.join(dataHome, linuxLegacyBinaryName),
      to: p.join(dataHome, linuxApplicationId),
      renameDirectory: renameDirectory,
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

List<DataFolderMove> dataFolderMovesForThisPlatform() {
  if (Platform.isWindows) return windowsDataFolderMoves(Platform.environment);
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
