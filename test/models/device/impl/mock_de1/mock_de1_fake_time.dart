import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/mock_de1/mock_de1.dart';

import '../../../../helpers/fake_time.dart';

const _fakeTimeStep = Duration(milliseconds: 10);
const _fakeTimeLimit = Duration(seconds: 30);

void fakeTimeTest(String description, Future<void> Function() body) {
  test(description, () => runInFakeTime(body));
}

void mockDe1Test(
  String description,
  MockDe1 Function() createMachine,
  Future<void> Function(MockDe1 machine) body,
) {
  fakeTimeTest(description, () async {
    final machine = createMachine();
    await machine.onConnect();
    try {
      await body(machine);
    } finally {
      await machine.onDisconnect();
    }
  });
}

Future<void> runInFakeTime(Future<void> Function() body) async {
  final time = FakeTime();
  var done = false;
  Object? error;
  StackTrace? stackTrace;
  time
      .run(body)
      .then(
        (_) => done = true,
        onError: (Object e, StackTrace s) {
          error = e;
          stackTrace = s;
          done = true;
        },
      );
  var elapsed = Duration.zero;
  while (!done && elapsed < _fakeTimeLimit) {
    await time.elapse(_fakeTimeStep);
    elapsed += _fakeTimeStep;
  }
  if (error != null) Error.throwWithStackTrace(error!, stackTrace!);
  if (!done) {
    fail('test body did not finish in $_fakeTimeLimit of simulated time');
  }
}

extension SimulatedTimeBound<T> on Future<T> {
  Future<T> withinSimulated(Duration bound) => timeout(bound);
}
