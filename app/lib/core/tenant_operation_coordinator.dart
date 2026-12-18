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
  Future<void>? _switchQueue;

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

  Future<void> switchTenant({
    required String? Function() currentTenantId,
    required String targetTenantId,
    bool Function()? canActivate,
    FutureOr<void> Function()? prepare,
    required FutureOr<void> Function() activate,
  }) {
    final previousSwitch = _switchQueue;
    final completedSwitch = Completer<void>();
    final completedSwitchFuture = completedSwitch.future;
    _switchQueue = completedSwitchFuture;

    return _runSwitch(
      previousSwitch: previousSwitch,
      completedSwitch: completedSwitch,
      completedSwitchFuture: completedSwitchFuture,
      currentTenantId: currentTenantId,
      targetTenantId: targetTenantId,
      canActivate: canActivate,
      prepare: prepare,
      activate: activate,
    );
  }

  Future<void> _runSwitch({
    required Future<void>? previousSwitch,
    required Completer<void> completedSwitch,
    required Future<void> completedSwitchFuture,
    required String? Function() currentTenantId,
    required String targetTenantId,
    required bool Function()? canActivate,
    required FutureOr<void> Function()? prepare,
    required FutureOr<void> Function() activate,
  }) async {
    if (previousSwitch != null) {
      await previousSwitch;
    }
    try {
      if (canActivate != null && !canActivate()) {
        return;
      }

      final current = currentTenantId();
      if (current == null || current == targetTenantId) {
        await prepare?.call();
        await activate();
        return;
      }

      final switching = Completer<void>();
      _switches[current] = switching;
      try {
        if ((_activeOperations[current] ?? 0) > 0) {
          final drained = Completer<void>();
          _drained[current] = drained;
          await drained.future;
        }
        await prepare?.call();
        await activate();
      } finally {
        _drained.remove(current);
        if (identical(_switches[current], switching)) {
          _switches.remove(current);
        }
        switching.complete();
      }
    } finally {
      completedSwitch.complete();
      if (identical(_switchQueue, completedSwitchFuture)) {
        _switchQueue = null;
      }
    }
  }
}
