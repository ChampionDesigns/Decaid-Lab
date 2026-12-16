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
    });

    test('is true when a newer state write came after the ticket', () {
      final epoch = StopEpoch();
      final idle = _state(epoch, De1StateEnum.idle);
      _state(epoch, De1StateEnum.espresso);

      expect(epoch.newerStateWriteStands(idle), isTrue);
    });

    test('is false when every newer state write was withdrawn', () {
      final epoch = StopEpoch();
      final idle = _state(epoch, De1StateEnum.idle);
      epoch.withdraw(_state(epoch, De1StateEnum.espresso));
      epoch.withdraw(_state(epoch, De1StateEnum.steam));

      expect(epoch.newerStateWriteStands(idle), isFalse);
    });

    test('ignores older state writes and writes to other endpoints', () {
      final epoch = StopEpoch();
      _state(epoch, De1StateEnum.espresso);
      final sleep = _state(epoch, De1StateEnum.sleep);
      final mmr = epoch.admit(Endpoint.writeToMMR, [0x04, 0x80, 0x38, 0x00]);

      expect(mmr.stop, isFalse);
      expect(mmr.stateSequence, isNull);
      expect(epoch.newerStateWriteStands(sleep), isFalse);
      expect(epoch.newerStateWriteStands(mmr), isFalse);
    });

    test('is true for a ticket that fell out of the recent window', () {
      final epoch = StopEpoch();
      final idle = _state(epoch, De1StateEnum.idle);
      for (var i = 0; i < StopEpoch.recentStateWriteWindow; i++) {
        epoch.withdraw(_state(epoch, De1StateEnum.espresso));
      }

      expect(epoch.newerStateWriteStands(idle), isTrue);
    });
  });
}
