import 'package:reaprime/src/models/device/transport/ble_operation_cancelled_exception.dart';
import 'package:universal_ble/universal_ble.dart';

final class BleQueueCancellation extends UniversalBleException
    implements BleOperationCancelledException {
  @override
  final Future<void> recovery;

  @override
  final bool linkRecoveryRequired;

  BleQueueCancellation.afterQueueFault({
    required super.message,
    required this.recovery,
  }) : linkRecoveryRequired = false,
       super(code: UniversalBleErrorCode.operationCancelled);

  BleQueueCancellation.forLinkRecovery({required super.message})
    : recovery = Future<void>.value(),
      linkRecoveryRequired = true,
      super(code: UniversalBleErrorCode.operationCancelled);
}
