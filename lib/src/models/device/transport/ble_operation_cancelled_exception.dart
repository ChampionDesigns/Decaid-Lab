abstract interface class BleOperationCancelledException implements Exception {
  Future<void> get recovery;

  bool get linkRecoveryRequired;
}
