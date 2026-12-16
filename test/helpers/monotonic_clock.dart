import 'package:clock/clock.dart';

Clock monotonicClock() {
  final origin = DateTime.now();
  final elapsed = Stopwatch()..start();
  return Clock(() => origin.add(elapsed.elapsed));
}
