import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/controllers/connection_manager.dart';
import 'package:reaprime/src/controllers/device_controller.dart';
import 'package:reaprime/src/models/device/impl/de1/unified_de1/unified_de1_transport.dart';
import 'package:reaprime/src/settings/settings_controller.dart';

import '../helpers/mock_de1_controller.dart';
import '../helpers/mock_device_discovery_service.dart';
import '../helpers/mock_device_scanner.dart';
import '../helpers/mock_scale_controller.dart';
import '../helpers/mock_settings_service.dart';
import '../helpers/ownership_serial_transport.dart';
import '../helpers/test_de1.dart';

void main() {
  group('serial resubscribe and the snapshot watchdog', () {
    late MockDeviceScanner scanner;
    late MockDe1Controller de1Controller;
    late ConnectionManager manager;
    late OwnershipSerialTransport serial;
    late UnifiedDe1Transport transport;
    late TestDe1 machine;

    void start(FakeAsync async) {
      scanner = MockDeviceScanner();
      de1Controller = MockDe1Controller(
        controller: DeviceController([MockDeviceDiscoveryService()]),
      );
      final settings = SettingsController(MockSettingsService());
      settings.loadSettings();
      async.flushMicrotasks();
      manager = ConnectionManager(
        deviceScanner: scanner,
        de1Controller: de1Controller,
        scaleController: MockScaleController(),
        settingsController: settings,
      );

      serial = OwnershipSerialTransport();
      transport = UnifiedDe1Transport(transport: serial);
      machine = TestDe1(deviceId: 'serial-de1');
      transport.shotSample.listen(
        (_) => machine.emitSnapshot(machine.snapshotSubject.value),
      );
      transport.connect();
      async.flushMicrotasks();
      serial.startStreaming(const Duration(milliseconds: 200));

      de1Controller.de1Subject.add(machine);
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 1));
    }

    void stop(FakeAsync async) {
      serial.stopStreaming();
      transport.dispose();
      manager.dispose();
      scanner.dispose();
      async.flushMicrotasks();
    }

    test('a resubscribe that restores the stream prevents the reconnect', () {
      fakeAsync((async) {
        start(async);

        serial.stealConversation();
        async.elapse(const Duration(seconds: 30));

        expect(serial.subscriptions, contains('M'));
        expect(manager.snapshotStalenessReconnects, 0);
        stop(async);
      });
    });

    test('the watchdog still reconnects when the resubscribe fails', () {
      fakeAsync((async) {
        start(async);

        serial.stealConversation();
        serial.ignoreAppLines = true;
        async.elapse(const Duration(seconds: 11));

        expect(manager.snapshotStalenessReconnects, 1);
        stop(async);
      });
    });
  });
}
