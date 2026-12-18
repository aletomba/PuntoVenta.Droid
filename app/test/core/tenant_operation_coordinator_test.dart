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
      var queuedOperationStarted = false;
      var activeTenantId = tenantA;

      final activeOperation = coordinator.run(tenantA, () async {
        activeOperationStarted.complete();
        await finishActiveOperation.future;
      });
      await activeOperationStarted.future;

      final activation = coordinator.switchTenant(
        currentTenantId: () => activeTenantId,
        targetTenantId: tenantB,
        activate: () => activeTenantId = tenantB,
      );
      final queuedOperation = coordinator.run(tenantA, () async {
        queuedOperationStarted = true;
      });
      await Future<void>.delayed(Duration.zero);

      expect(activeTenantId, tenantA);
      expect(queuedOperationStarted, isFalse);

      finishActiveOperation.complete();
      await activeOperation;
      await activation;
      await expectLater(
        queuedOperation,
        throwsA(isA<TenantOperationCancelledException>()),
      );

      expect(activeTenantId, tenantB);
      expect(queuedOperationStarted, isFalse);
    },
  );

  test('serializes restoration and login tenant transitions', () async {
    const tenantA = 'tenant-a';
    const tenantB = 'tenant-b';
    final coordinator = TenantOperationCoordinator();
    final openingTenantA = Completer<void>();
    final finishOpeningTenantA = Completer<void>();
    final activeOperationStarted = Completer<void>();
    final finishActiveOperation = Completer<void>();
    String? activeTenantId;
    late Future<void> activeOperation;

    final restoration = coordinator.switchTenant(
      currentTenantId: () => activeTenantId,
      targetTenantId: tenantA,
      prepare: () async {
        openingTenantA.complete();
        await finishOpeningTenantA.future;
      },
      activate: () {
        activeTenantId = tenantA;
        activeOperation = coordinator.run(tenantA, () async {
          activeOperationStarted.complete();
          await finishActiveOperation.future;
        });
      },
    );
    await openingTenantA.future;

    var loginActivated = false;
    final login = coordinator.switchTenant(
      currentTenantId: () => activeTenantId,
      targetTenantId: tenantB,
      activate: () {
        loginActivated = true;
        activeTenantId = tenantB;
      },
    );
    await Future<void>.delayed(Duration.zero);
    expect(loginActivated, isFalse);

    finishOpeningTenantA.complete();
    await activeOperationStarted.future;
    await Future<void>.delayed(Duration.zero);
    expect(activeTenantId, tenantA);
    expect(loginActivated, isFalse);

    finishActiveOperation.complete();
    await Future.wait([restoration, activeOperation, login]);
    expect(activeTenantId, tenantB);
  });

  test(
    'skips stale transitions before gating current tenant operations',
    () async {
      const tenantA = 'tenant-a';
      const tenantB = 'tenant-b';
      final coordinator = TenantOperationCoordinator();
      final activeOperationStarted = Completer<void>();
      final finishActiveOperation = Completer<void>();
      var activeTenantId = tenantB;
      var staleActivationRan = false;
      var nextOperationStarted = false;

      final activeOperation = coordinator.run(tenantB, () async {
        activeOperationStarted.complete();
        await finishActiveOperation.future;
      });
      await activeOperationStarted.future;

      await coordinator.switchTenant(
        currentTenantId: () => activeTenantId,
        targetTenantId: tenantA,
        canActivate: () => false,
        activate: () {
          staleActivationRan = true;
          activeTenantId = tenantA;
        },
      );

      await coordinator.run(tenantB, () async {
        nextOperationStarted = true;
      });
      expect(nextOperationStarted, isTrue);
      expect(staleActivationRan, isFalse);
      expect(activeTenantId, tenantB);

      finishActiveOperation.complete();
      await activeOperation;
    },
  );
}
