final class PendingStops {
  final Set<String> _machineIds = {};

  bool isPending(String machineId) => _machineIds.contains(machineId);

  void mark(String machineId) => _machineIds.add(machineId);

  void clear(String machineId) => _machineIds.remove(machineId);
}
