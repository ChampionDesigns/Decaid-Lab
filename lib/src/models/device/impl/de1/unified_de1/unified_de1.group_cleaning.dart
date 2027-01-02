part of 'unified_de1.dart';

const Duration _groupCleaningReadTimeout = Duration(seconds: 2);

mixin GroupCleaningDevice on UnifiedDe1
    implements GroupCleaningCapability, StartRefusalCapability {
  @override
  bool get groupCleaningSupported => _groupCleaningSupported;

  @override
  Future<GroupCleaningStatus> readGroupCleaningStatus() async {
    _requireGroupCleaning();
    return GroupCleaningStatus.decode(await _readRow(BengleMmr.cleanStatus));
  }

  @override
  Future<void> startGroupCleaning(GroupCleaningRun run) async {
    _requireGroupCleaning();
    final request = switch (run) {
      GroupCleaningRun.clean => De1StateEnum.clean,
      GroupCleaningRun.rinse => De1StateEnum.cleanRinse,
    };
    await _transport.writeWithResponse(
      Endpoint.requestedState,
      Uint8List.fromList([request.hexValue]),
      retryOnTimeout: false,
    );
  }

  @override
  Future<StartRefusal> readStartRefusal() async =>
      StartRefusal.decode(await _readRow(BengleMmr.startRefused));

  void _requireGroupCleaning() {
    if (!_groupCleaningSupported) {
      throw const GroupCleaningUnsupportedException();
    }
  }

  Future<List<int>> _readRow(BengleMmr item) async {
    final frame = await _mmrReadRaw(
      item.address,
      length: item.length ~/ 4 - 1,
      label: item.name,
      timeout: _groupCleaningReadTimeout,
      retries: 0,
      retryOnTimeout: false,
    );
    return frame.skip(4).toList();
  }
}
