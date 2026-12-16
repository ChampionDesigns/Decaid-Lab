import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/models/device/impl/de1/de1.models.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/requested_state_write.dart';

StateWriteTicket _state(StopEpoch epoch, De1StateEnum state) =>
    epoch.admit(Endpoint.requestedState, [state.hexValue]);

void main() {
  group('StopEpoch.newerStateWriteStands', () {
    test('is false when no state write came after the ticket', () {
      final epoch = StopEpoch();
      final idle = _state(epoch, De1StateEnum.idle);

      expect(idle.stop, isTrue);
      expect(epoch.newerStateWriteStands(idle), isFalse);
      expect(epoch.newerDispatchEnded(idle), isNull);
    });

    test('is false while a newer state write is only admitted', () {
      final epoch = StopEpoch();
      final idle = _state(epoch, De1StateEnum.idle);
      _state(epoch, De1StateEnum.espresso);

      expect(epoch.newerStateWriteStands(idle), isFalse);
      expect(epoch.newerDispatchEnded(idle), isNull);
    });

    test('waits for a dispatched newer state write and is true when it may '
        'be on the wire', () async {
      final epoch = StopEpoch();
      final idle = _state(epoch, De1StateEnum.idle);
      final espresso = _state(epoch, De1StateEnum.espresso);
      epoch.dispatch(espresso);

      expect(epoch.newerStateWriteStands(idle), isFalse);
      final ended = epoch.newerDispatchEnded(idle);
      expect(ended, isNotNull);
      epoch.markMayBeOnWire(espresso);
      await ended;

      expect(epoch.newerStateWriteStands(idle), isTrue);
      expect(epoch.newerDispatchEnded(idle), isNull);
    });

    test('is false when a dispatched newer state write is cancelled before '
        'the wire', () async {
      final epoch = StopEpoch();
      final idle = _state(epoch, De1StateEnum.idle);
      final espresso = _state(epoch, De1StateEnum.espresso);
      final steam = _state(epoch, De1StateEnum.steam);
      epoch.dispatch(espresso);
      epoch.dispatch(steam);

      epoch.returnUnsent(espresso);
      expect(epoch.newerDispatchEnded(idle), isNotNull);
      epoch.withdraw(steam);
      epoch.withdraw(espresso);

      expect(epoch.newerDispatchEnded(idle), isNull);
      expect(epoch.newerStateWriteStands(idle), isFalse);
    });

    test('is false when every newer state write was withdrawn', () {
      final epoch = StopEpoch();
      final idle = _state(epoch, De1StateEnum.idle);
      epoch.withdraw(_state(epoch, De1StateEnum.espresso));
      epoch.withdraw(_state(epoch, De1StateEnum.steam));

      expect(epoch.newerStateWriteStands(idle), isFalse);
    });

    test('is false after 33 withdrawn newer state writes', () {
      final epoch = StopEpoch();
      final idle = _state(epoch, De1StateEnum.idle);
      for (var i = 0; i < 33; i++) {
        final espresso = _state(epoch, De1StateEnum.espresso);
        epoch.dispatch(espresso);
        epoch.returnUnsent(espresso);
        epoch.withdraw(espresso);
      }

      expect(epoch.newerStateWriteStands(idle), isFalse);
      expect(epoch.newerDispatchEnded(idle), isNull);
    });

    test('a withdraw does not undo a write that may be on the wire', () {
      final epoch = StopEpoch();
      final idle = _state(epoch, De1StateEnum.idle);
      final espresso = _state(epoch, De1StateEnum.espresso);
      epoch.dispatch(espresso);
      epoch.markMayBeOnWire(espresso);
      epoch.withdraw(espresso);

      expect(epoch.newerStateWriteStands(idle), isTrue);
    });

    test('ignores older state writes and writes to other endpoints', () {
      final epoch = StopEpoch();
      final espresso = _state(epoch, De1StateEnum.espresso);
      epoch.dispatch(espresso);
      epoch.markMayBeOnWire(espresso);
      final sleep = _state(epoch, De1StateEnum.sleep);
      final mmr = epoch.admit(Endpoint.writeToMMR, [0x04, 0x80, 0x38, 0x00]);
      epoch.dispatch(mmr);
      epoch.markMayBeOnWire(mmr);

      expect(mmr.stop, isFalse);
      expect(mmr.stateSequence, isNull);
      expect(epoch.newerStateWriteStands(sleep), isFalse);
      expect(epoch.newerStateWriteStands(mmr), isFalse);
      expect(epoch.newerDispatchEnded(sleep), isNull);
    });
  });
}
