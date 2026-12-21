import 'dart:async';

final class PendingStops {
  int _order = 0;
  final Map<String, int> _newestDecision = {};
  final Set<String> _machineIds = {};
  final Set<String> _idleClaims = {};
  final StreamController<String> _marked = StreamController.broadcast(
    sync: true,
  );

  Stream<String> get marked => _marked.stream;

  int nextOrder() => ++_order;

  bool isPending(String machineId) => _machineIds.contains(machineId);

  void mark(String machineId, int order) {
    if (!_accept(machineId, order)) return;
    _machineIds.add(machineId);
    _marked.add(machineId);
  }

  void clear(String machineId, int order) {
    if (_accept(machineId, order)) _machineIds.remove(machineId);
  }

  bool claimIdle(String machineId) => _idleClaims.add(machineId);

  void releaseIdle(String machineId) => _idleClaims.remove(machineId);

  bool _accept(String machineId, int order) {
    if (order < (_newestDecision[machineId] ?? 0)) return false;
    _newestDecision[machineId] = order;
    return true;
  }
}
