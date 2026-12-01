import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:reaprime/src/services/storage/data_folder_move.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('data_folder_move_test');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<void> writeMarker(String folder, [String name = 'marker.txt']) async {
    await Directory(folder).create(recursive: true);
    await File(p.join(folder, name)).writeAsString(name);
  }

  Future<List<String>> noProcesses() async => const [];

  bool hasMarker(String folder, [String name = 'marker.txt']) =>
      File(p.join(folder, name)).existsSync();

  group('Windows', () {
    late String appData;
    late String localAppData;
    late List<DataFolderMove> moves;

    String oldRoaming() => p.join(appData, 'net.tadel', 'Decide');
    String newRoaming() => p.join(appData, 'net.tadel', 'Decaid Lab');

    setUp(() {
      appData = p.join(root.path, 'Roaming');
      localAppData = p.join(root.path, 'Local');
      moves = windowsDataFolderMoves({
        'APPDATA': appData,
        'LOCALAPPDATA': localAppData,
      });
    });

    test('builds the roaming and the local folder pair from net.tadel', () {
      expect(moves.map((m) => (m.from, m.to)), [
        (oldRoaming(), newRoaming()),
        (
          p.join(localAppData, 'net.tadel', 'Decide'),
          p.join(localAppData, 'net.tadel', 'Decaid Lab'),
        ),
      ]);
    });

    test('skips a root whose environment variable is missing or empty', () {
      expect(
        windowsDataFolderMoves({'APPDATA': '', 'LOCALAPPDATA': ''}),
        isEmpty,
      );
      expect(windowsDataFolderMoves({'APPDATA': appData}).map((m) => m.from), [
        oldRoaming(),
      ]);
    });

    test('old folder only: renames it to the new name', () async {
      await writeMarker(oldRoaming());

      final report = await moveDataFolders(moves);

      expect(report.failed, isFalse);
      expect(hasMarker(newRoaming()), isTrue);
      expect(Directory(oldRoaming()).existsSync(), isFalse);
      expect(report.logLines, hasLength(1));
      expect(report.logLines.single, contains('moved'));
    });

    test('new folder only: changes nothing', () async {
      await writeMarker(newRoaming());

      final report = await moveDataFolders(moves);

      expect(report.failed, isFalse);
      expect(hasMarker(newRoaming()), isTrue);
      expect(Directory(oldRoaming()).existsSync(), isFalse);
      expect(report.logLines, isEmpty);
    });

    test('both folders, new one empty: renames the old one', () async {
      await writeMarker(oldRoaming());
      await Directory(newRoaming()).create(recursive: true);

      final report = await moveDataFolders(moves);

      expect(report.failed, isFalse);
      expect(hasMarker(newRoaming()), isTrue);
      expect(Directory(oldRoaming()).existsSync(), isFalse);
    });

    test(
      'both folders hold data: moves nothing, keeps both, logs one line',
      () async {
        await writeMarker(oldRoaming(), 'old.txt');
        await writeMarker(newRoaming(), 'new.txt');

        final report = await moveDataFolders(moves);

        expect(report.failed, isFalse);
        expect(hasMarker(oldRoaming(), 'old.txt'), isTrue);
        expect(hasMarker(newRoaming(), 'new.txt'), isTrue);
        expect(hasMarker(newRoaming(), 'old.txt'), isFalse);
        expect(report.logLines, hasLength(1));
        expect(report.logLines.single, contains(newRoaming()));
        expect(report.logLines.single, contains(oldRoaming()));
      },
    );

    test(
      'rename fails: reports the failure, writes nothing, keeps the old folder',
      () async {
        await writeMarker(oldRoaming());
        final failing = windowsDataFolderMoves(
          {'APPDATA': appData, 'LOCALAPPDATA': localAppData},
          renameDirectory: (_, _) async =>
              throw const FileSystemException('in use'),
        );

        final report = await moveDataFolders(failing);

        expect(report.failed, isTrue);
        expect(report.failedMove?.from, oldRoaming());
        expect(hasMarker(oldRoaming()), isTrue);
        expect(Directory(newRoaming()).existsSync(), isFalse);
        expect(report.results, hasLength(1));
      },
    );

    test(
      'an unreadable old folder reports a failure and changes nothing',
      () async {
        await writeMarker(oldRoaming());
        await Process.run('chmod', ['000', oldRoaming()]);
        addTearDown(() => Process.run('chmod', ['755', oldRoaming()]));

        final report = await moveDataFolders(moves);

        expect(report.failed, isTrue);
        expect(report.failedMove?.from, oldRoaming());
        expect(Directory(newRoaming()).existsSync(), isFalse);
        expect(Directory(oldRoaming()).existsSync(), isTrue);
      },
      skip: Platform.isWindows,
    );

    test('a second start changes nothing', () async {
      await writeMarker(oldRoaming());
      await moveDataFolders(moves);

      final second = await moveDataFolders(moves);

      expect(second.failed, isFalse);
      expect(second.logLines, isEmpty);
      expect(hasMarker(newRoaming()), isTrue);
      expect(Directory(oldRoaming()).existsSync(), isFalse);
    });

    test('moves the local folder too', () async {
      final oldLocal = p.join(localAppData, 'net.tadel', 'Decide');
      final newLocal = p.join(localAppData, 'net.tadel', 'Decaid Lab');
      await writeMarker(oldLocal);

      await moveDataFolders(moves);

      expect(hasMarker(newLocal), isTrue);
      expect(Directory(oldLocal).existsSync(), isFalse);
    });

    test('an empty old folder is left alone', () async {
      await Directory(oldRoaming()).create(recursive: true);

      final report = await moveDataFolders(moves);

      expect(report.logLines, isEmpty);
      expect(Directory(newRoaming()).existsSync(), isFalse);
    });
  });

  group('Linux', () {
    late String dataHome;
    late List<DataFolderMove> moves;

    String legacy() => p.join(dataHome, 'decaid-canary');
    String appId() => p.join(dataHome, 'com.decentespresso.decaid-canary');

    setUp(() {
      dataHome = p.join(root.path, 'xdg-data');
      moves = linuxDataFolderMoves({
        'XDG_DATA_HOME': dataHome,
      }, processExecutables: noProcesses);
    });

    test('uses XDG_DATA_HOME, else HOME/.local/share', () {
      expect(moves.map((m) => (m.from, m.to)), [(legacy(), appId())]);
      expect(
        linuxDataFolderMoves({'XDG_DATA_HOME': '', 'HOME': '/home/u'})
            .single
            .to,
        p.join(
          '/home/u',
          '.local',
          'share',
          'com.decentespresso.decaid-canary',
        ),
      );
      expect(linuxDataFolderMoves({}), isEmpty);
    });

    test('legacy folder only: renames it to the app id folder', () async {
      await writeMarker(legacy());

      final report = await moveDataFolders(moves);

      expect(report.failed, isFalse);
      expect(hasMarker(appId()), isTrue);
      expect(Directory(legacy()).existsSync(), isFalse);
    });

    test('app id folder only: changes nothing', () async {
      await writeMarker(appId());

      final report = await moveDataFolders(moves);

      expect(report.logLines, isEmpty);
      expect(hasMarker(appId()), isTrue);
    });

    test('both folders, app id folder empty: renames the legacy one', () async {
      await writeMarker(legacy());
      await Directory(appId()).create(recursive: true);

      await moveDataFolders(moves);

      expect(hasMarker(appId()), isTrue);
      expect(Directory(legacy()).existsSync(), isFalse);
    });

    test('both folders hold data: keeps both, logs one line', () async {
      await writeMarker(legacy(), 'old.txt');
      await writeMarker(appId(), 'new.txt');

      final report = await moveDataFolders(moves);

      expect(report.failed, isFalse);
      expect(hasMarker(legacy(), 'old.txt'), isTrue);
      expect(hasMarker(appId(), 'new.txt'), isTrue);
      expect(report.logLines, hasLength(1));
    });

    test(
      'rename fails: reports it, writes nothing, keeps the legacy folder',
      () async {
        await writeMarker(legacy());
        final failing = linuxDataFolderMoves(
          {'XDG_DATA_HOME': dataHome},
          processExecutables: noProcesses,
          renameDirectory: (_, _) async =>
              throw const FileSystemException('busy'),
        );

        final report = await moveDataFolders(failing);

        expect(report.failed, isTrue);
        expect(hasMarker(legacy()), isTrue);
        expect(Directory(appId()).existsSync(), isFalse);
      },
    );

    test('a second start changes nothing', () async {
      await writeMarker(legacy());
      await moveDataFolders(moves);

      final second = await moveDataFolders(moves);

      expect(second.logLines, isEmpty);
      expect(hasMarker(appId()), isTrue);
    });

    for (final running in [
      '/opt/decaid/decaid-canary',
      '/tmp/.mount_x/usr/lib/decaid-canary/decaid-canary (deleted)',
    ]) {
      test('old program running ($running): fails, moves nothing', () async {
        await writeMarker(legacy());
        final guarded = linuxDataFolderMoves({
          'XDG_DATA_HOME': dataHome,
        }, processExecutables: () async => ['/usr/bin/bash', running]);

        final report = await moveDataFolders(guarded);

        expect(report.failedMove?.from, legacy());
        expect(hasMarker(legacy()), isTrue);
        expect(Directory(appId()).existsSync(), isFalse);
      });
    }

    test('other programs running: the legacy folder moves', () async {
      await writeMarker(legacy());
      final guarded = linuxDataFolderMoves(
        {'XDG_DATA_HOME': dataHome},
        processExecutables: () async => [
          '/usr/bin/bash',
          '/opt/decaid-lab/decaid-lab',
          '/opt/decaid-canary-tools/helper',
        ],
      );

      final report = await moveDataFolders(guarded);

      expect(report.failed, isFalse);
      expect(hasMarker(appId()), isTrue);
    });

    test('no legacy folder: the process list is not read', () async {
      var reads = 0;
      final guarded = linuxDataFolderMoves(
        {'XDG_DATA_HOME': dataHome},
        processExecutables: () async {
          reads++;
          return ['/opt/decaid/decaid-canary'];
        },
      );

      final report = await moveDataFolders(guarded);

      expect(report.failed, isFalse);
      expect(reads, 0);
    });

    test('linuxProcessExecutables reads every numeric exe link', () async {
      final proc = p.join(root.path, 'proc');
      await Directory(p.join(proc, '123')).create(recursive: true);
      await Link(p.join(proc, '123', 'exe'))
          .create('/opt/decaid/decaid-canary');
      await Directory(p.join(proc, '456')).create(recursive: true);
      await Directory(p.join(proc, 'self')).create(recursive: true);
      await Link(p.join(proc, 'self', 'exe')).create('/usr/bin/other');

      expect(await linuxProcessExecutables(procRoot: proc), [
        '/opt/decaid/decaid-canary',
      ]);
      expect(
        await linuxProcessExecutables(procRoot: p.join(root.path, 'none')),
        isEmpty,
      );
    });
  });

  group('prepareStartupStorage', () {
    late String appData;
    late List<DataFolderMove> moves;
    late List<String> calls;

    String oldRoaming() => p.join(appData, 'net.tadel', 'Decide');
    String newRoaming() => p.join(appData, 'net.tadel', 'Decaid Lab');

    setUp(() async {
      appData = p.join(root.path, 'Roaming');
      moves = windowsDataFolderMoves({'APPDATA': appData});
      calls = [];
      await writeMarker(oldRoaming());
    });

    test('moves the data folder before the storage paths print', () async {
      bool? movedWhenPrinted;

      final report = await prepareStartupStorage(
        moves: moves,
        printStoragePaths: true,
        initializePreferences: () async => calls.add('preferences'),
        printPaths: () async {
          calls.add('print');
          movedWhenPrinted =
              hasMarker(newRoaming()) && !Directory(oldRoaming()).existsSync();
        },
      );

      expect(report.failed, isFalse);
      expect(calls, ['preferences', 'print']);
      expect(movedWhenPrinted, isTrue);
    });

    test('moves the data folder before the preferences load', () async {
      bool? movedWhenLoaded;

      await prepareStartupStorage(
        moves: moves,
        printStoragePaths: false,
        initializePreferences: () async {
          movedWhenLoaded = hasMarker(newRoaming());
        },
        printPaths: () async => calls.add('print'),
      );

      expect(movedWhenLoaded, isTrue);
      expect(calls, isEmpty);
    });

    test(
      'a failed move stops before the preferences load and the print',
      () async {
        final failing = windowsDataFolderMoves(
          {'APPDATA': appData},
          renameDirectory: (_, _) async =>
              throw const FileSystemException('in use'),
        );

        final report = await prepareStartupStorage(
          moves: failing,
          printStoragePaths: true,
          initializePreferences: () async => calls.add('preferences'),
          printPaths: () async => calls.add('print'),
        );

        expect(report.failed, isTrue);
        expect(calls, isEmpty);
        expect(hasMarker(oldRoaming()), isTrue);
      },
    );
  });

  group('windowsKnownFolderRoots', () {
    const roaming = '{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}';
    const local = '{F1B32785-6FBA-4FCF-9D55-7B8E7F157091}';

    test(
      'reads RoamingAppData and LocalAppData from the Known Folders',
      () async {
        final asked = <String>[];
        final roots = await windowsKnownFolderRoots(
          getPath: (folderId) async {
            asked.add(folderId);
            return switch (folderId) {
              roaming => r'C:\Users\u\AppData\Roaming',
              local => r'C:\Users\u\AppData\Local',
              _ => null,
            };
          },
        );

        expect(asked, [roaming, local]);
        expect(roots, {
          'APPDATA': r'C:\Users\u\AppData\Roaming',
          'LOCALAPPDATA': r'C:\Users\u\AppData\Local',
        });
        expect(windowsDataFolderMoves(roots).map((m) => m.from), [
          p.join(r'C:\Users\u\AppData\Roaming', 'net.tadel', 'Decide'),
          p.join(r'C:\Users\u\AppData\Local', 'net.tadel', 'Decide'),
        ]);
      },
    );

    test('skips a Known Folder that has no path or fails', () async {
      final roots = await windowsKnownFolderRoots(
        getPath: (folderId) async =>
            folderId == roaming ? throw Exception('no known folder') : null,
      );

      expect(roots, isEmpty);
    });
  });
}
