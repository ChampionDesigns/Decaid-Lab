class StartRefusal {
  const StartRefusal({
    required this.count,
    required this.requestedState,
    required this.reason,
  });

  factory StartRefusal.decode(List<int> payload) => StartRefusal(
    count: payload[0],
    requestedState: payload[1],
    reason: payload[2],
  );

  final int count;
  final int requestedState;
  final int reason;

  Map<String, dynamic> toJson() => {
    'count': count,
    'requestedState': requestedState,
    'reason': reason,
  };
}

abstract interface class StartRefusalCapability {
  Future<StartRefusal> readStartRefusal();
}
