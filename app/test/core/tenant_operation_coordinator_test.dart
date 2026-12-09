import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:punto_venta/core/tenant_operation_coordinator.dart';

void main() {
  test(
    'drains tenant operations before activation and gates new operations',
    () async {
      const tenantA = 'tenant-a';
      const tenantB = 'tenant-b';
      final coordinator = TenantOperationCoordinator();
      final activeOperationStarted = Completer<void>();
      final finishActiveOperation = Completer<void>();
      final queuedOperationStarted = Completer<void>();
      var activeTenantId = tenantA;

      final activeOperation = coordinator.run(tenantA, () async {
        activeOperationStarted.complete();
        await finishActiveOperation.future;
      });
      await activeOperationStarted.future;

      final activation = coordinator.switchTenant(tenantA, () {
        activeTenantId = tenantB;
      });
      final queuedOperation = coordinator.run(tenantA, () async {
        queuedOperationStarted.complete();
      });
      await Future<void>.delayed(Duration.zero);

      expect(activeTenantId, tenantA);
      expect(queuedOperationStarted.isCompleted, isFalse);

      finishActiveOperation.complete();
      await activeOperation;
      await activation;
      await queuedOperationStarted.future;
      await queuedOperation;

      expect(activeTenantId, tenantB);
    },
  );
}
