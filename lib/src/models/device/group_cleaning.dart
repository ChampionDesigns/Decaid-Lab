import 'dart:typed_data';

const int kGroupCleaningFeatureCapsBit = 0x08;

enum GroupCleaningRun { clean, rinse }

class GroupCleaningStatus {
  const GroupCleaningStatus({
    required this.run,
    required this.stage,
    required this.block,
    required this.repeat,
    required this.secondsLeft,
    required this.result,
    required this.safeToOpen,
    required this.rinseNecessary,
  });

  factory GroupCleaningStatus.decode(List<int> payload) {
    final data = ByteData.sublistView(Uint8List.fromList(payload));
    final secondsLeft = data.getUint16(4, Endian.little);
    final signs = data.getUint8(7);
    return GroupCleaningStatus(
      run: data.getUint8(0),
      stage: data.getUint8(1),
      block: data.getUint8(2),
      repeat: data.getUint8(3),
      secondsLeft: secondsLeft == 0xFFFF ? null : secondsLeft,
      result: data.getUint8(6),
      safeToOpen: (signs & 0x01) != 0,
      rinseNecessary: (signs & 0x02) != 0,
    );
  }

  final int run;
  final int stage;
  final int block;
  final int repeat;
  final int? secondsLeft;
  final int result;
  final bool safeToOpen;
  final bool rinseNecessary;

  Map<String, dynamic> toJson() => {
    'run': run,
    'stage': stage,
    'block': block,
    'repeat': repeat,
    'secondsLeft': secondsLeft,
    'result': result,
    'safeToOpen': safeToOpen,
    'rinseNecessary': rinseNecessary,
  };
}

abstract interface class GroupCleaningCapability {
  bool get groupCleaningSupported;

  Future<GroupCleaningStatus> readGroupCleaningStatus();

  Future<void> startGroupCleaning(GroupCleaningRun run);
}

class GroupCleaningUnsupportedException implements Exception {
  const GroupCleaningUnsupportedException();

  @override
  String toString() =>
      'GroupCleaningUnsupportedException: groupCleaning is not supported';
}

class GroupCleaningStartPendingException implements Exception {
  const GroupCleaningStartPendingException();

  @override
  String toString() =>
      'GroupCleaningStartPendingException: a group cleaning start is already '
      'pending';
}
