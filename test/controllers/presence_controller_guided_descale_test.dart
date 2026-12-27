import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/de1_controller.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/controllers/presence_controller.dart';
import 'package:reaprime/src/models/device/guided_descale.dart';
import 'package:reaprime/src/models/device/machine.dart';
import 'package:reaprime/src/models/wake_schedule.dart';
import 'package:reaprime/src/settings/settings_controller.dart';

import '../helpers/mock_settings_service.dart';
import '../helpers/test_de1.dart';

GuidedDescaleStatus _status({int step = 0, bool acidFlag = false}) =>
    GuidedDescaleStatus.decode([
      step, 0, 0, 0, acidFlag ? 1 : 0, 0, 255, 255, //
      255, 255, 255, 255, 255, 255, 255, 0,
    ]);

class _DescaleDe1 extends TestDe1 implements GuidedDescaleCapability {
  _DescaleDe1({this.supported = true, GuidedDescaleStatus? status})
    : status = status ?? _status();

  final bool supported;
  GuidedDescaleStatus status;
  int failNextReads = 0;
  int reads = 0;
  void Function()? onRead;

  @override
  MachineInfo get machineInfo => MachineInfo(
    version: '1400',
    model: '1',
    serialNumber: '1',
    groupHeadControllerPresent: false,
    extra: {},
  );

  @override
  bool get guidedDescaleSupported => supported;

  @override
  bool get guidedDescaleReported => supported;

  @override
  Future<GuidedDescaleStatus> readGuidedDescaleStatus() async {
    reads++;
    onRead?.call();
    if (failNextReads > 0) {
      failNextReads--;
      throw StateError('simulated read failure');
    }
    return status;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late SettingsController settings;

  setUp(() async {
    settings = SettingsController(MockSettingsService());
    await settings.loadSettings();
    await settings.setUserPresenceEnabled(true);
    await settings.setSleepTimeoutMinutes(15);
  });

  Iterable<MachineState> runSleepTimeout(
    _DescaleDe1 machine,
    MachineState state, {
    Duration duration = const Duration(minutes: 16),
  }) {
    late List<MachineState> requests;
    fakeAsync((async) {
      final controller = De1Controller(controller: DeviceController(const []));
      final presence = PresenceController(
        de1Controller: controller,
        settingsController: settings,
        clock: () => DateTime(2026, 1, 15, 8),
      )..initialize();
      controller.adoptDevice(machine);
      async.flushMicrotasks();
      machine.emitStateAndSubstate(state, MachineSubstate.idle);
      async.flushMicrotasks();
      async.elapse(duration);
      requests = List.of(machine.requestedStates);
      presence.dispose();
      controller.dispose();
    });
    return requests;
  }

  for (final state in [MachineState.idle, MachineState.needsWater]) {
    group('auto sleep in ${state.name}', () {
      test('sends no Sleep in a session', () {
        final machine = _DescaleDe1(status: _status(step: 2));
        expect(runSleepTimeout(machine, state), isEmpty);
        expect(machine.reads, 1);
      });

      test('sends no Sleep when only the acid flag is set', () {
        final machine = _DescaleDe1(status: _status(acidFlag: true));
        expect(runSleepTimeout(machine, state), isEmpty);
        expect(machine.reads, 1);
      });

      test('sends no Sleep after a failed read and tries again', () {
        final machine = _DescaleDe1()..failNextReads = 1;
        expect(runSleepTimeout(machine, state), isEmpty);
        expect(machine.reads, 1);

        final next = _DescaleDe1()..failNextReads = 1;
        expect(
          runSleepTimeout(next, state, duration: const Duration(minutes: 31)),
          [MachineState.sleeping],
        );
        expect(next.reads, 2);
      });

      test('sends Sleep when no session runs', () {
        final machine = _DescaleDe1();
        expect(runSleepTimeout(machine, state), [MachineState.sleeping]);
        expect(machine.reads, 1);
      });

      test('sends Sleep without a read on a machine without support', () {
        final machine = _DescaleDe1(supported: false);
        expect(runSleepTimeout(machine, state), [MachineState.sleeping]);
        expect(machine.reads, 0);
      });

      test('sends no Sleep when a drink starts during the read', () {
        final machine = _DescaleDe1();
        machine.onRead = () => machine.emitStateAndSubstate(
          MachineState.espresso,
          MachineSubstate.pouring,
        );
        expect(runSleepTimeout(machine, state), isEmpty);
      });
    });
  }

  for (final state in guidedDescaleOnlyStates) {
    test('the sleep timeout waits in ${state.name}', () {
      final machine = _DescaleDe1();
      expect(runSleepTimeout(machine, state), isEmpty);
      expect(machine.reads, 0);
    });
  }

  List<MachineState> runWake(_DescaleDe1 machine) {
    late List<MachineState> requests;
    fakeAsync((async) {
      settings.setWakeSchedules(
        WakeSchedule.serializeList([
          WakeSchedule(
            id: 'wake',
            hour: 7,
            minute: 0,
            daysOfWeek: {},
            enabled: true,
          ),
        ]),
      );
      async.flushMicrotasks();
      final controller = De1Controller(controller: DeviceController(const []));
      final presence = PresenceController(
        de1Controller: controller,
        settingsController: settings,
        clock: () => DateTime(2026, 1, 15, 6, 59),
      )..initialize();
      controller.adoptDevice(machine);
      async.flushMicrotasks();
      machine.emitStateAndSubstate(MachineState.sleeping, MachineSubstate.idle);
      async.flushMicrotasks();
      presence.clockOverride = () => DateTime(2026, 1, 15, 7);
      async.elapse(const Duration(seconds: 89));
      requests = List.of(machine.requestedStates);
      presence.dispose();
      controller.dispose();
    });
    return requests;
  }

  group('wake plan', () {
    test('one failed read gives exactly one wake request', () {
      final machine = _DescaleDe1()..failNextReads = 1;
      expect(runWake(machine), [MachineState.schedIdle]);
      expect(machine.reads, 2);
    });

    test('sends no wake while the acid flag is set', () {
      final machine = _DescaleDe1(status: _status(acidFlag: true));
      expect(runWake(machine), isEmpty);
      expect(machine.reads, 1);
    });

    test('wakes without a read on a machine without support', () {
      final machine = _DescaleDe1(supported: false);
      expect(runWake(machine), [MachineState.schedIdle]);
      expect(machine.reads, 0);
    });
  });
}
