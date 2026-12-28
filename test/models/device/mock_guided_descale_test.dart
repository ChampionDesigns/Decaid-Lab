import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/guided_descale.dart';
import 'package:reaprime/src/models/device/impl/bengle/mock_guided_descale.dart';
import 'package:reaprime/src/models/device/machine.dart';

const _tickLimit = 1000;

void main() {
  late MockGuidedDescale machine;

  setUp(() => machine = MockGuidedDescale());

  List<GuidedDescaleStatus> tickUntil(
    bool Function(GuidedDescaleStatus) matches,
  ) {
    final seen = [machine.status];
    while (!matches(seen.last)) {
      if (seen.length > _tickLimit) fail('the status did not come');
      machine.tick();
      seen.add(machine.status);
    }
    return seen;
  }

  void answer(int action) => machine.command(
    action: action,
    promptNumber: machine.status.promptNumber,
  );

  List<int?> pauses(List<GuidedDescaleStatus> statuses) {
    final result = <int?>[];
    var paused = false;
    for (final status in statuses) {
      if (status.plannedPause &&
          (!paused || result.last != status.plannedPauseSeconds)) {
        result.add(status.plannedPauseSeconds);
      }
      paused = status.plannedPause;
    }
    return result;
  }

  void coolDown() {
    machine.start(GuidedDescalePhase.cooldown);
    answer(1);
    tickUntil((_) => machine.snapshot.state == MachineState.idle);
  }

  void openRinse() {
    coolDown();
    machine.start(GuidedDescalePhase.acid);
    answer(2);
    tickUntil((s) => s.prompt == 4);
    answer(1);
  }

  test('the cool-down pumps, pauses with a countdown and pumps again', () {
    machine.start(GuidedDescalePhase.cooldown);
    expect(machine.status.plannedPause, isFalse);
    answer(1);
    expect(machine.status.plannedPause, isFalse);

    final seen = tickUntil((_) => machine.snapshot.state == MachineState.idle);

    expect(pauses(seen), [10, 5]);
    expect(seen[seen.length - 2].plannedPause, isFalse);
    expect(seen.map((s) => s.step), everyElement(2));
    expect(machine.status.plannedPause, isFalse);
  });

  test('the first reading comes after the first pass', () {
    coolDown();
    expect(machine.status.flowFirst, isNull);
    expect(machine.status.lastFlow, isNull);
    machine.start(GuidedDescalePhase.acid);
    answer(2);
    final seen = tickUntil((s) => s.prompt == 4);
    expect(
      seen.where((s) => s.step == 5).map((s) => s.flowFirst),
      everyElement(isNull),
    );
    expect(machine.status.flowFirst, isNotNull);
    expect(machine.status.flowLast, isNotNull);
  });

  test('a stop before the end of the pass leaves no first reading', () {
    coolDown();
    machine.start(GuidedDescalePhase.acid);
    machine.requestIdle();
    answer(1);
    tickUntil((s) => s.prompt == 8);
    answer(1);
    tickUntil((s) => s.prompt == 5);
    answer(1);
    tickUntil((s) => s.step == 0 && !s.acidFlag);
    expect(machine.record.restrictionBefore, isNull);
    expect(machine.record.flowBefore, isNull);
    expect(machine.record.message, 0);
  });

  test('the tank prompt waits for action 1', () {
    openRinse();
    final before = tickUntil((s) => s.prompt == 8);
    expect(pauses(before), isEmpty);
    final number = machine.status.promptNumber;
    expect(number, isNot(0));

    for (var i = 0; i < _tickLimit; i++) {
      machine.tick();
    }
    machine.command(action: 2, promptNumber: number);
    machine.command(action: 1, promptNumber: number + 1);

    expect(machine.status.step, 7);
    expect(machine.status.prompt, 8);
    expect(machine.status.promptNumber, number);
    expect(machine.status.plannedPause, isFalse);
  });

  test('the rinse goes on after the tank prompt with a soak', () {
    openRinse();
    tickUntil((s) => s.prompt == 8);
    answer(1);
    expect(machine.status.step, 7);
    expect(machine.status.prompt, 0);
    expect(machine.status.plannedPause, isTrue);
    expect(machine.status.plannedPauseSeconds, isNull);

    final seen = tickUntil((s) => s.prompt != 0);

    expect(machine.status.prompt, 5);
    expect(pauses(seen), [null, 10, 5]);
    expect(
      seen.map((s) => s.progress).nonNulls,
      everyElement(inClosedOpenRange(0, 101)),
    );
  });

  test('the tank prompt opens again in the next session', () {
    for (var session = 0; session < 2; session++) {
      openRinse();
      tickUntil((s) => s.prompt == 8);
      answer(1);
      tickUntil((s) => s.prompt == 5);
      answer(1);
      tickUntil((s) => s.step == 0 && !s.acidFlag);
    }
    expect(machine.record.sessionCount, 2);
  });
}
