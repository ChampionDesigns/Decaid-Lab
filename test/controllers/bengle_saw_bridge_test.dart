import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/bengle_saw_bridge.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/workflow_controller.dart';
import 'package:reaprime/src/controllers/workflow_device_sync.dart';
import 'package:reaprime/src/models/data/profile.dart';
import 'package:reaprime/src/models/data/workflow_context.dart';
import 'package:reaprime/src/models/device/bengle_interface.dart';
import 'package:reaprime/src/models/device/de1_interface.dart';
import 'package:reaprime/src/models/device/de1_rawmessage.dart';
import 'package:reaprime/src/models/device/device.dart';
import 'package:reaprime/src/models/device/led_strip.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/device/scale.dart';
import 'package:reaprime/src/models/device/device_implementation.dart';
import 'package:reaprime/src/models/device/transport/data_transport.dart';
import 'package:rxdart/rxdart.dart';

import '../helpers/fake_time.dart';
import '../helpers/mock_device_discovery_service.dart';
import '../helpers/test_de1.dart';

class _RecordingBengle implements BengleInterface {
  _RecordingBengle();

  @override
  String get deviceId => 'rec-bengle';
  @override
  String get name => 'Bengle-rec';
  @override
  DeviceType get type => DeviceType.machine;

  @override
  DeviceImplementation get implementation => DeviceImplementation.unifiedDe1;

  @override
  TransportType get transportType => TransportType.unknown;

  final List<double> sawWrites = [];
  double _saw = 0.0;
  double? blockedSaw;
  Completer<void>? sawEntered;
  Completer<void>? sawRelease;
  int _inFlight = 0;
  int maxInFlight = 0;

  @override
  Future<void> setStopAtWeightTarget(double grams) async {
    sawWrites.add(grams);
    _inFlight++;
    maxInFlight = maxInFlight < _inFlight ? _inFlight : maxInFlight;
    try {
      if (grams == blockedSaw) {
        if (!(sawEntered?.isCompleted ?? true)) {
          sawEntered!.complete();
        }
        await sawRelease!.future;
      }
      _saw = grams;
    } finally {
      _inFlight--;
    }
  }

  @override
  Future<double> getStopAtWeightTarget() async => _saw;

  @override
  Stream<double> get stopAtWeightTarget => Stream.value(_saw);

  @override
  Stream<ConnectionState> get connectionState =>
      Stream.value(ConnectionState.connected);

  @override
  Stream<ScaleSnapshot> get weightSnapshot => const Stream.empty();

  @override
  Stream<LedStripState> get ledStripState => const Stream.empty();

  @override
  Future<void> onConnect() async {}

  @override
  Future<void> disconnect() async {}

  @override
  Stream<bool> get ready => Stream<bool>.value(true);

  @override
  Stream<De1ShotSettings> get shotSettings => Stream.value(
    De1ShotSettings(
      steamSetting: 0,
      targetSteamTemp: 150,
      targetSteamDuration: 30,
      targetHotWaterTemp: 75,
      targetHotWaterVolume: 50,
      targetHotWaterDuration: 30,
      targetShotVolume: 36,
      groupTemp: 94,
    ),
  );

  Completer<void>? connectPhase;

  @override
  Future<void> setFanThreshhold(int temp) async => connectPhase?.future;

  @override
  Future<double> getSteamFlow() async => 0;

  @override
  Future<double> getHotWaterFlow() async => 0;

  @override
  Future<double> getFlushFlow() async => 0;

  @override
  Future<double> getFlushTimeout() async => 0;

  @override
  Future<double> getFlushTemperature() async => 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _ShotBengle extends _RecordingBengle {
  final snapshots = BehaviorSubject<MachineSnapshot>();
  final List<String> writes = [];

  void report(MachineState state, MachineSubstate substate) => snapshots.add(
    MachineSnapshot(
      timestamp: DateTime(2026),
      state: MachineStateSnapshot(state: state, substate: substate),
      flow: 0,
      pressure: 0,
      targetFlow: 0,
      targetPressure: 0,
      mixTemperature: 90,
      groupTemperature: 90,
      targetMixTemperature: 93,
      targetGroupTemperature: 93,
      profileFrame: 0,
      steamTemperature: 0,
    ),
  );

  @override
  Stream<MachineSnapshot> get currentSnapshot => snapshots.stream;

  @override
  Stream<De1RawMessage> get rawOutStream => const Stream.empty();

  @override
  Future<void> setProfile(Profile profile) async => writes.add(profile.title);

  @override
  Future<void> setStopAtWeightTarget(double grams) async =>
      writes.add('$grams g');
}

const _debounce = Duration(milliseconds: 20);
const _writeWaitCap = Duration(seconds: 2);

void main() {
  late WorkflowController workflow;
  late DeviceController deviceController;
  late De1Controller de1Controller;

  setUp(() async {
    workflow = WorkflowController();
    deviceController = DeviceController([MockDeviceDiscoveryService()]);
    await deviceController.initialize();
    de1Controller = De1Controller(controller: deviceController);
  });

  Future<void> connectBengle(BengleInterface bengle) async {
    await de1Controller.connectToDe1(bengle);
  }

  Future<void> pumpDebounce() async {
    await Future<void>.delayed(_debounce + const Duration(milliseconds: 30));
  }

  Future<void> pumpUntilWrites(List<double> writes, int count) async {
    await pumpDebounce();
    final waited = Stopwatch()..start();
    while (writes.length < count) {
      if (waited.elapsed >= _writeWaitCap) {
        fail(
          'expected $count SAW write(s) within '
          '${_writeWaitCap.inMilliseconds} ms after the debounce, got $writes',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test(
    'targetYield change writes to connected Bengle after debounce',
    () async {
      final bengle = _RecordingBengle();
      await connectBengle(bengle);

      final bridge = BengleSawBridge(
        workflowController: workflow,
        de1Controller: de1Controller,
        debounce: _debounce,
      );
      await Future<void>.delayed(Duration.zero);
      bengle.sawWrites.clear();

      final ctx = workflow.currentWorkflow.context ?? const WorkflowContext();
      workflow.updateWorkflow(context: ctx.copyWith(targetYield: 30.0));
      await pumpUntilWrites(bengle.sawWrites, 1);

      expect(bengle.sawWrites, [30.0]);
      await bridge.dispose();
    },
  );

  test('debounce coalesces rapid edits into a single write', () async {
    final bengle = _RecordingBengle();
    await connectBengle(bengle);

    final bridge = BengleSawBridge(
      workflowController: workflow,
      de1Controller: de1Controller,
      debounce: _debounce,
    );
    await Future<void>.delayed(Duration.zero);
    bengle.sawWrites.clear();

    final base = workflow.currentWorkflow.context ?? const WorkflowContext();
    for (final y in [29.0, 30.0, 31.0, 32.0]) {
      workflow.updateWorkflow(context: base.copyWith(targetYield: y));
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    await pumpUntilWrites(bengle.sawWrites, 1);

    expect(bengle.sawWrites, [32.0]);
    await bridge.dispose();
  });

  test('latest target waits for an in-flight write', () async {
    final bengle = _RecordingBengle();
    await connectBengle(bengle);

    final bridge = BengleSawBridge(
      workflowController: workflow,
      de1Controller: de1Controller,
      debounce: _debounce,
    );
    await Future<void>.delayed(Duration.zero);
    bengle.sawWrites.clear();

    final base = workflow.currentWorkflow.context ?? const WorkflowContext();
    bengle.blockedSaw = 30.0;
    bengle.sawEntered = Completer<void>();
    bengle.sawRelease = Completer<void>();
    workflow.updateWorkflow(context: base.copyWith(targetYield: 30.0));
    await bengle.sawEntered!.future;

    workflow.updateWorkflow(context: base.copyWith(targetYield: 31.0));
    await pumpDebounce();
    expect(bengle.sawWrites, [30.0]);
    expect(bengle.maxInFlight, 1);

    bengle.sawRelease!.complete();
    await pumpUntilWrites(bengle.sawWrites, 2);
    expect(bengle.sawWrites, [30.0, 31.0]);
    expect(bengle.maxInFlight, 1);
    await bridge.dispose();
  });

  test('reconnect writes the target to the replacement Bengle', () async {
    final oldBengle = _RecordingBengle();
    await connectBengle(oldBengle);

    final bridge = BengleSawBridge(
      workflowController: workflow,
      de1Controller: de1Controller,
      debounce: _debounce,
    );
    await Future<void>.delayed(Duration.zero);
    oldBengle.sawWrites.clear();

    final base = workflow.currentWorkflow.context ?? const WorkflowContext();
    oldBengle.blockedSaw = 30.0;
    oldBengle.sawEntered = Completer<void>();
    oldBengle.sawRelease = Completer<void>();
    workflow.updateWorkflow(context: base.copyWith(targetYield: 30.0));
    await oldBengle.sawEntered!.future.timeout(const Duration(seconds: 2));

    final replacement = _RecordingBengle();
    await connectBengle(replacement);
    await Future<void>.delayed(Duration.zero);
    expect(replacement.sawWrites, isEmpty);

    oldBengle.sawRelease!.complete();
    await Future<void>.delayed(Duration.zero);
    expect(replacement.sawWrites, [30.0]);
    expect(oldBengle.maxInFlight, 1);
    await bridge.dispose();
  });

  test('no write when connected machine is not Bengle', () async {
    final de1 = TestDe1();
    await de1Controller.connectToDe1(de1);
    de1.emitShotSettings(
      De1ShotSettings(
        steamSetting: 0,
        targetSteamTemp: 150,
        targetSteamDuration: 30,
        targetHotWaterTemp: 75,
        targetHotWaterVolume: 50,
        targetHotWaterDuration: 30,
        targetShotVolume: 36,
        groupTemp: 94.0,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final bridge = BengleSawBridge(
      workflowController: workflow,
      de1Controller: de1Controller,
      debounce: _debounce,
    );

    final ctx = workflow.currentWorkflow.context ?? const WorkflowContext();
    workflow.updateWorkflow(context: ctx.copyWith(targetYield: 30.0));
    await pumpDebounce();

    expect(de1.requestedStates, isEmpty);
    de1.dispose();
    await bridge.dispose();
  });

  test('re-applies current target on Bengle (re)connect', () async {
    final ctx = workflow.currentWorkflow.context ?? const WorkflowContext();
    workflow.updateWorkflow(context: ctx.copyWith(targetYield: 28.0));

    final bridge = BengleSawBridge(
      workflowController: workflow,
      de1Controller: de1Controller,
      debounce: _debounce,
    );

    final bengle = _RecordingBengle();
    await connectBengle(bengle);
    await pumpUntilWrites(bengle.sawWrites, 1);

    expect(bengle.sawWrites, contains(28.0));
    await bridge.dispose();
  });

  group('a connect phase longer than the write limit', () {
    void setYield(double grams) {
      final context =
          workflow.currentWorkflow.context ?? const WorkflowContext();
      workflow.updateWorkflow(context: context.copyWith(targetYield: grams));
    }

    Future<void> startConnection(FakeTime time, _RecordingBengle bengle) {
      time.run(() {
        bengle.connectPhase = Completer<void>();
        unawaited(de1Controller.connectToDe1(bengle));
      });
      return time.elapse(const Duration(seconds: 3));
    }

    Future<void> endConnectPhase(FakeTime time, _RecordingBengle bengle) async {
      await time.elapse(const Duration(seconds: 3));
      time.run(() => bengle.connectPhase!.complete());
      await time.elapse(const Duration(seconds: 1));
    }

    FakeTime startBridge() {
      final time = FakeTime();
      time.run(() {
        de1Controller = De1Controller(controller: deviceController);
        setYield(28);
        final bridge = BengleSawBridge(
          workflowController: workflow,
          de1Controller: de1Controller,
        );
        addTearDown(bridge.dispose);
      });
      return time;
    }

    test('sends the target one time at its end', () async {
      final time = startBridge();
      final bengle = _RecordingBengle();
      await startConnection(time, bengle);
      await endConnectPhase(time, bengle);

      expect(bengle.sawWrites, [28.0]);
    });

    test('sends only the newest target after a change in the phase', () async {
      final time = startBridge();
      final bengle = _RecordingBengle();
      await startConnection(time, bengle);
      time.run(() => setYield(40));
      await endConnectPhase(time, bengle);

      expect(bengle.sawWrites, [40.0]);
    });

    test('sends the target again at a second connection', () async {
      final time = startBridge();
      final bengle = _RecordingBengle();
      await startConnection(time, bengle);
      await endConnectPhase(time, bengle);
      time.run(() => de1Controller.retireConnectedDevice(bengle));
      await startConnection(time, bengle);
      await endConnectPhase(time, bengle);

      expect(bengle.sawWrites, [28.0, 28.0]);
    });
  });

  test('dispose stops further writes', () async {
    final bengle = _RecordingBengle();
    await connectBengle(bengle);

    final bridge = BengleSawBridge(
      workflowController: workflow,
      de1Controller: de1Controller,
      debounce: _debounce,
    );
    await Future<void>.delayed(Duration.zero);
    await bridge.dispose();
    bengle.sawWrites.clear();

    final ctx = workflow.currentWorkflow.context ?? const WorkflowContext();
    workflow.updateWorkflow(context: ctx.copyWith(targetYield: 42.0));
    await pumpDebounce();

    expect(bengle.sawWrites, isEmpty);
  });

  test('zero target is propagated (SAW off)', () async {
    final bengle = _RecordingBengle();
    await connectBengle(bengle);

    final bridge = BengleSawBridge(
      workflowController: workflow,
      de1Controller: de1Controller,
      debounce: _debounce,
    );
    await Future<void>.delayed(Duration.zero);
    bengle.sawWrites.clear();

    final ctx = workflow.currentWorkflow.context ?? const WorkflowContext();
    workflow.updateWorkflow(context: ctx.copyWith(targetYield: 0.0));
    await pumpUntilWrites(bengle.sawWrites, 1);

    expect(bengle.sawWrites, [0.0]);
    await bridge.dispose();
  });

  test('queue saturation retries the current target', () async {
    await de1Controller.dispose();
    de1Controller = De1Controller(
      controller: deviceController,
      maxPendingDeviceWrites: 0,
    );
    final bengle = _RecordingBengle();
    await connectBengle(bengle);
    final bridge = BengleSawBridge(
      workflowController: workflow,
      de1Controller: de1Controller,
      debounce: _debounce,
    );
    await Future<void>.delayed(Duration.zero);
    bengle.sawWrites.clear();

    final started = Completer<void>();
    final release = Completer<void>();
    final active = de1Controller.runDeviceWrite((_) async {
      started.complete();
      await release.future;
    });
    await started.future;

    final context = workflow.currentWorkflow.context ?? const WorkflowContext();
    workflow.updateWorkflow(context: context.copyWith(targetYield: 42.0));
    await pumpDebounce();
    expect(bengle.sawWrites, isEmpty);

    release.complete();
    await active;
    await pumpUntilWrites(bengle.sawWrites, 1);

    expect(bengle.sawWrites, [42.0]);
    await bridge.dispose();
  });

  test(
    'reconnect replaces a saturated retry with the new generation',
    () async {
      await de1Controller.dispose();
      de1Controller = De1Controller(
        controller: deviceController,
        maxPendingDeviceWrites: 0,
      );
      final first = _RecordingBengle();
      await connectBengle(first);
      final bridge = BengleSawBridge(
        workflowController: workflow,
        de1Controller: de1Controller,
        debounce: _debounce,
      );
      await Future<void>.delayed(Duration.zero);

      final started = Completer<void>();
      final release = Completer<void>();
      final active = de1Controller.runDeviceWrite((_) async {
        started.complete();
        await release.future;
      });
      final activeResult = expectLater(active, throwsA(isA<StateError>()));
      await started.future;
      final context =
          workflow.currentWorkflow.context ?? const WorkflowContext();
      workflow.updateWorkflow(context: context.copyWith(targetYield: 42.0));
      await pumpDebounce();

      final replacement = _RecordingBengle();
      await connectBengle(replacement);
      await pumpDebounce();
      release.complete();
      await activeResult;
      await pumpUntilWrites(replacement.sawWrites, 1);

      expect(replacement.sawWrites, [42.0]);
      await bridge.dispose();
    },
  );

  group('a recipe change in a shot', () {
    late _ShotBengle bengle;
    late WorkflowDeviceSync sync;

    Profile profile(String title) =>
        workflow.currentWorkflow.profile.copyWith(title: title);

    Future<void> select(String title, double targetYield) {
      final current = workflow.currentWorkflow;
      workflow.setWorkflow(
        current.copyWith(
          profile: profile(title),
          context: (current.context ?? const WorkflowContext()).copyWith(
            targetYield: targetYield,
          ),
        ),
      );
      return pumpDebounce();
    }

    Future<void> report(MachineState state, MachineSubstate substate) {
      bengle.report(state, substate);
      return pumpDebounce();
    }

    setUp(() async {
      await select('A', 36);
      sync = WorkflowDeviceSync(
        workflowController: workflow,
        de1Controller: de1Controller,
      );
      final bridge = BengleSawBridge(
        workflowController: workflow,
        de1Controller: de1Controller,
        workflowDeviceSync: sync,
        debounce: _debounce,
      );
      bengle = _ShotBengle();
      addTearDown(bengle.snapshots.close);
      addTearDown(sync.dispose);
      addTearDown(bridge.dispose);
      await connectBengle(bengle);
      await report(MachineState.idle, MachineSubstate.idle);
      expect(bengle.writes, unorderedEquals(['A', '36.0 g']));
      await report(MachineState.espresso, MachineSubstate.pouring);
      bengle.writes.clear();
    });

    test('another recipe sends its profile and its stop weight one time each, '
        'after the pour', () async {
      await select('B', 18);
      expect(bengle.writes, isEmpty);

      await report(MachineState.espresso, MachineSubstate.pouringDone);
      await report(MachineState.idle, MachineSubstate.idle);

      expect(bengle.writes, ['B', '18.0 g']);
    });

    test('a posted profile holds the stop weight of its workflow', () async {
      expect(await sync.uploadDirect(profile('B')), isTrue);
      await select('B', 18);
      expect(bengle.writes, isEmpty);

      await report(MachineState.espresso, MachineSubstate.pouringDone);

      expect(bengle.writes, ['B', '18.0 g']);
    });

    test('a change of only the yield goes to the running shot', () async {
      await select('A', 40);

      expect(bengle.writes, ['40.0 g']);
    });

    test('a return to the profile of the shot sends the present '
        'yield', () async {
      await select('B', 18);
      await select('A', 40);
      expect(bengle.writes, ['40.0 g']);

      await report(MachineState.espresso, MachineSubstate.pouringDone);
      expect(bengle.writes, ['40.0 g']);
    });

    test('a posted return never sends the yield of the other '
        'recipe', () async {
      await sync.uploadDirect(profile('B'));
      await select('B', 18);

      expect(await sync.uploadDirect(profile('A')), isFalse);
      await pumpDebounce();
      expect(bengle.writes, isEmpty);
      await select('A', 40);

      expect(bengle.writes, ['40.0 g']);
    });

    group('from a client that posts the profile of its record and puts the '
        'yield into the target weight', () {
      Profile recordOf(String title, double targetWeight) =>
          profile(title).copyWith(targetWeight: targetWeight);

      Future<void> put(Profile record, double targetYield) {
        final current = workflow.currentWorkflow;
        workflow.setWorkflow(
          current.copyWith(
            profile: record.copyWith(targetWeight: targetYield),
            context: current.context?.copyWith(targetYield: targetYield),
          ),
        );
        return pumpDebounce();
      }

      Future<void> stepYield(double targetYield) {
        final current = workflow.currentWorkflow;
        workflow.setWorkflow(
          current.copyWith(
            context: current.context?.copyWith(targetYield: targetYield),
          ),
        );
        return pumpDebounce();
      }

      Future<void> startPourOf(Profile record, double targetYield) async {
        await report(MachineState.idle, MachineSubstate.idle);
        await sync.uploadDirect(record);
        await put(record, targetYield);
        await report(MachineState.espresso, MachineSubstate.pouring);
        bengle.writes.clear();
      }

      test('a return to the running profile is not held', () async {
        final running = recordOf('Running', 0);
        final other = recordOf('Other', 0);
        await startPourOf(running, 40);

        expect(await sync.uploadDirect(other), isTrue);
        await put(other, 18);
        expect(await sync.uploadDirect(running), isFalse);
        await put(running, 40);
        await report(MachineState.espresso, MachineSubstate.pouringDone);

        expect(bengle.writes, isEmpty);
      });

      test('a yield step after the return goes to the running '
          'shot', () async {
        final running = recordOf('Running', 36);
        final other = recordOf('Other', 0);
        await startPourOf(running, 36);
        await stepYield(42);

        await sync.uploadDirect(other);
        await put(other, 18);
        expect(await sync.uploadDirect(running), isFalse);
        await put(running, 42);
        await stepYield(44);

        expect(bengle.writes, ['42.0 g', '44.0 g']);
      });
    });

    test('a reconnect in the pour keeps the stop weight of a held recipe '
        'back', () async {
      await select('B', 18);
      de1Controller.retireConnectedDevice(bengle);
      await connectBengle(bengle);
      await pumpDebounce();
      expect(bengle.writes, isEmpty);

      await report(MachineState.espresso, MachineSubstate.pouringDone);

      expect(bengle.writes, unorderedEquals(['B', '18.0 g']));
    });
  });
}
