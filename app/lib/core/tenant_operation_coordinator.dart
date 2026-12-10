import 'dart:async';

class TenantOperationCancelledException implements Exception {
  const TenantOperationCancelledException(this.tenantId);

  final String tenantId;

  @override
  String toString() =>
      'La operación del comercio $tenantId se canceló porque cambió la sesión activa.';
}

class TenantOperationCoordinator {
  final Map<String, int> _activeOperations = {};
  final Map<String, Completer<void>> _drained = {};
  final Map<String, Completer<void>> _switches = {};

  Future<T> run<T>(String tenantId, Future<T> Function() operation) async {
    final switching = _switches[tenantId];
    if (switching != null) {
      await switching.future;
      throw TenantOperationCancelledException(tenantId);
    }

    _activeOperations.update(tenantId, (count) => count + 1, ifAbsent: () => 1);
    try {
      return await operation();
    } finally {
      final remaining = _activeOperations[tenantId]! - 1;
      if (remaining == 0) {
        _activeOperations.remove(tenantId);
        _drained.remove(tenantId)?.complete();
      } else {
        _activeOperations[tenantId] = remaining;
      }
    }
  }

  Future<void> switchTenant(
    String? currentTenantId,
    FutureOr<void> Function() activate,
  ) async {
    if (currentTenantId == null) {
      await activate();
      return;
    }

    final switching = Completer<void>();
    _switches[currentTenantId] = switching;
    try {
      if ((_activeOperations[currentTenantId] ?? 0) > 0) {
        final drained = Completer<void>();
        _drained[currentTenantId] = drained;
        await drained.future;
      }
      await activate();
    } finally {
      _drained.remove(currentTenantId);
      _switches.remove(currentTenantId);
      switching.complete();
    }
  }
}
