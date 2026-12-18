import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:punto_venta/core/providers.dart';
import 'package:punto_venta/core/tenant_operation_coordinator.dart';
import 'package:punto_venta/data/auth/auth_repository.dart';
import 'package:punto_venta/data/local/app_database.dart';
import 'package:punto_venta/data/local/tenant_database_manager.dart';

void main() {
  const tenantId = 'c3e6620a-7fd0-43eb-9fc9-a6de068304d9';

  test(
    'restores only the last verified tenant database while offline',
    () async {
      final manager = TenantDatabaseManager(
        databaseFactory: (_) => AppDatabase.forTesting(NativeDatabase.memory()),
      );
      final container = ProviderContainer(
        overrides: [
          authTokenStoreProvider.overrideWithValue(
            _SavedTokenStore(_tokens(tenantId: tenantId)),
          ),
          tenantDatabaseManagerProvider.overrideWithValue(manager),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(manager.closeAll);

      await container.read(tenantBootstrapProvider.future);

      expect(container.read(activeTenantIdProvider), tenantId);
      expect(
        identical(
          container.read(appDatabaseProvider),
          manager.databaseForTenant(tenantId),
        ),
        isTrue,
      );
    },
  );

  test(
    'does not open a tenant database for legacy tokens without identity',
    () async {
      var factoryCalls = 0;
      final manager = TenantDatabaseManager(
        databaseFactory: (_) {
          factoryCalls++;
          return AppDatabase.forTesting(NativeDatabase.memory());
        },
      );
      final container = ProviderContainer(
        overrides: [
          authTokenStoreProvider.overrideWithValue(_SavedTokenStore(_tokens())),
          tenantDatabaseManagerProvider.overrideWithValue(manager),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(manager.closeAll);

      await container.read(tenantBootstrapProvider.future);

      expect(container.read(activeTenantIdProvider), isNull);
      expect(factoryCalls, 0);
      expect(
        () => container.read(appDatabaseProvider),
        throwsA(
          predicate(
            (error) => error.toString().contains(
              'No hay un comercio autenticado y verificado.',
            ),
          ),
        ),
      );
    },
  );

  test(
    'does not restore a stale tenant after a newer session commits',
    () async {
      const tenantA = 'c3e6620a-7fd0-43eb-9fc9-a6de068304d9';
      const tenantB = '5f176db1-29c2-42d2-8e4c-c33f9414f421';
      final tokenStore = _GatedTokenStore();
      final openedTenants = <String>[];
      final manager = TenantDatabaseManager(
        databaseFactory: (tenantId) {
          openedTenants.add(tenantId);
          return AppDatabase.forTesting(NativeDatabase.memory());
        },
      );
      final container = ProviderContainer(
        overrides: [
          authTokenStoreProvider.overrideWithValue(tokenStore),
          tenantDatabaseManagerProvider.overrideWithValue(manager),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(manager.closeAll);

      final bootstrap = container.read(tenantBootstrapProvider.future);
      await tokenStore.loadStarted.future;

      await manager.openTenant(tenantB);
      final committed = await container
          .read(activeTenantIdProvider.notifier)
          .commitTenantSession(tenantB, () async {
            tokenStore.savedTokens = _tokens(tenantId: tenantB);
            return true;
          });
      expect(committed, isTrue);

      tokenStore.pendingLoad.complete(_tokens(tenantId: tenantA));
      await bootstrap;

      expect(container.read(activeTenantIdProvider), tenantB);
      expect(
        container.read(appDatabaseProvider),
        manager.databaseForTenant(tenantB),
      );
      expect(openedTenants, [tenantB]);
    },
  );

  test(
    'waits for tenant restoration and its operations before committing a login',
    () async {
      const tenantA = 'c3e6620a-29c2-42d2-8e4c-c33f9414f421';
      const tenantB = '5f176db1-29c2-42d2-8e4c-c33f9414f421';
      final manager = _GatedTenantDatabaseManager(tenantA);
      final coordinator = TenantOperationCoordinator();
      final container = ProviderContainer(
        overrides: [
          authTokenStoreProvider.overrideWithValue(
            _SavedTokenStore(_tokens(tenantId: tenantA)),
          ),
          tenantDatabaseManagerProvider.overrideWithValue(manager),
          tenantOperationCoordinatorProvider.overrideWithValue(coordinator),
        ],
      );
      final operationStarted = Completer<void>();
      final finishOperation = Completer<void>();
      final tenantAActivated = Completer<void>();
      late Future<void> activeOperation;
      late Future<void> bootstrap;
      late Future<bool> login;
      var persistStarted = false;
      var bootstrapStarted = false;
      var loginStarted = false;
      final subscription = container.listen(activeTenantIdProvider, (
        previous,
        next,
      ) {
        if (next == tenantA && !tenantAActivated.isCompleted) {
          activeOperation = coordinator.run(tenantA, () async {
            operationStarted.complete();
            await finishOperation.future;
          });
          tenantAActivated.complete();
        }
      });
      addTearDown(() async {
        if (!manager.finishOpening.isCompleted) {
          manager.finishOpening.complete();
        }
        if (!finishOperation.isCompleted) {
          finishOperation.complete();
        }
        subscription.close();
        if (bootstrapStarted) {
          await bootstrap.then<void>((_) {}, onError: (Object _) {});
        }
        if (loginStarted) {
          await login.then<bool>((_) => true, onError: (Object _) => false);
        }
        if (tenantAActivated.isCompleted) {
          await activeOperation.then<void>((_) {}, onError: (Object _) {});
        }
        container.dispose();
        await manager.closeAll();
      });

      bootstrap = container.read(tenantBootstrapProvider.future);
      bootstrapStarted = true;
      await manager.openStarted.future;
      await manager.openTenant(tenantB);
      login = container
          .read(activeTenantIdProvider.notifier)
          .commitTenantSession(tenantB, () async {
            persistStarted = true;
            return true;
          });
      loginStarted = true;
      await Future<void>.delayed(Duration.zero);
      final persistedWhileOpeningA = persistStarted;

      manager.finishOpening.complete();
      await tenantAActivated.future.timeout(const Duration(seconds: 2));
      await operationStarted.future;
      await Future<void>.delayed(Duration.zero);
      final persistedBeforeAOperationFinished = persistStarted;

      finishOperation.complete();
      await Future.wait([bootstrap, login, activeOperation]);

      expect(persistedWhileOpeningA, isFalse);
      expect(persistedBeforeAOperationFinished, isFalse);
      expect(container.read(activeTenantIdProvider), tenantB);
    },
  );

  test(
    'does not cancel active tenant operations for a stale restoration',
    () async {
      const tenantA = 'c3e6620a-29c2-42d2-8e4c-c33f9414f421';
      const tenantB = '5f176db1-29c2-42d2-8e4c-c33f9414f421';
      final tokenStore = _GatedTokenStore();
      final openedTenants = <String>[];
      final manager = TenantDatabaseManager(
        databaseFactory: (tenantId) {
          openedTenants.add(tenantId);
          return AppDatabase.forTesting(NativeDatabase.memory());
        },
      );
      final coordinator = TenantOperationCoordinator();
      final container = ProviderContainer(
        overrides: [
          authTokenStoreProvider.overrideWithValue(tokenStore),
          tenantDatabaseManagerProvider.overrideWithValue(manager),
          tenantOperationCoordinatorProvider.overrideWithValue(coordinator),
        ],
      );
      final finishOperation = Completer<void>();
      var operationStarted = false;
      Object? operationError;
      var nextOperationStarted = false;
      Object? nextOperationError;
      var persistStarted = false;
      final finishPersist = Completer<bool>();
      late Future<void> bootstrap;
      late Future<bool> renewal;
      late Future<void> operation;
      late Future<void> nextOperation;
      var bootstrapStarted = false;
      var renewalStarted = false;
      var operationScheduled = false;
      var nextOperationScheduled = false;
      addTearDown(() async {
        if (!tokenStore.pendingLoad.isCompleted) {
          tokenStore.pendingLoad.complete(_tokens(tenantId: tenantA));
        }
        if (!finishPersist.isCompleted) {
          finishPersist.complete(true);
        }
        if (!finishOperation.isCompleted) {
          finishOperation.complete();
        }
        if (bootstrapStarted) {
          await bootstrap.then<void>((_) {}, onError: (Object _) {});
        }
        if (renewalStarted) {
          await renewal.then<bool>(
            (value) => value,
            onError: (Object _) => false,
          );
        }
        if (operationScheduled) {
          await operation.then<void>((_) {}, onError: (Object _) {});
        }
        if (nextOperationScheduled) {
          await nextOperation.then<void>((_) {}, onError: (Object _) {});
        }
        container.dispose();
        await manager.closeAll();
      });

      await manager.openTenant(tenantB);
      final notifier = container.read(activeTenantIdProvider.notifier);
      expect(
        await notifier.commitTenantSession(tenantB, () async => true),
        isTrue,
      );

      bootstrap = container.read(tenantBootstrapProvider.future);
      bootstrapStarted = true;
      await tokenStore.loadStarted.future;
      renewal = notifier.commitTenantSession(tenantB, () async {
        persistStarted = true;
        return finishPersist.future;
      });
      renewalStarted = true;
      await Future<void>.delayed(Duration.zero);
      expect(persistStarted, isTrue);

      operation = coordinator
          .run(tenantB, () async {
            operationStarted = true;
            await finishOperation.future;
          })
          .then<void>(
            (_) {},
            onError: (Object error) {
              operationError = error;
            },
          );
      operationScheduled = true;
      await Future<void>.delayed(Duration.zero);
      final operationStartedDuringRenewal = operationStarted;

      tokenStore.pendingLoad.complete(_tokens(tenantId: tenantA));
      await Future<void>.delayed(Duration.zero);
      finishPersist.complete(true);

      expect(await renewal, isTrue);
      await Future<void>.delayed(Duration.zero);
      nextOperation = coordinator
          .run(tenantB, () async {
            nextOperationStarted = true;
          })
          .then<void>(
            (_) {},
            onError: (Object error) {
              nextOperationError = error;
            },
          );
      nextOperationScheduled = true;
      await Future<void>.delayed(Duration.zero);
      final restoredWithoutDrainingB = await bootstrap
          .then((_) => true)
          .timeout(const Duration(seconds: 1), onTimeout: () => false);

      finishOperation.complete();
      await Future.wait([bootstrap, operation, nextOperation]);

      expect(operationStartedDuringRenewal, isTrue);
      expect(operationError, isNull);
      expect(restoredWithoutDrainingB, isTrue);
      expect(nextOperationStarted, isTrue);
      expect(nextOperationError, isNull);
      expect(container.read(activeTenantIdProvider), tenantB);
      expect(openedTenants, [tenantB]);
    },
  );
}

class _SavedTokenStore implements AuthTokenStore {
  _SavedTokenStore(this.tokens);

  final AuthTokens? tokens;

  @override
  Future<int> beginAttempt() async => 1;

  @override
  Future<AuthTokens?> load() async => tokens;

  @override
  Future<bool> saveIfCurrent(
    AuthTokens tokens,
    int attemptId,
    bool Function() isCurrent,
  ) async => isCurrent();
}

class _GatedTokenStore implements AuthTokenStore {
  final loadStarted = Completer<void>();
  final pendingLoad = Completer<AuthTokens?>();
  AuthTokens? savedTokens;

  @override
  Future<int> beginAttempt() async => 1;

  @override
  Future<AuthTokens?> load() {
    loadStarted.complete();
    return pendingLoad.future;
  }

  @override
  Future<bool> saveIfCurrent(
    AuthTokens tokens,
    int attemptId,
    bool Function() isCurrent,
  ) async {
    if (!isCurrent()) {
      return false;
    }
    savedTokens = tokens;
    return true;
  }
}

class _GatedTenantDatabaseManager extends TenantDatabaseManager {
  _GatedTenantDatabaseManager(this.gatedTenantId)
    : super(
        databaseFactory: (_) => AppDatabase.forTesting(NativeDatabase.memory()),
      );

  final String gatedTenantId;
  final openStarted = Completer<void>();
  final finishOpening = Completer<void>();

  @override
  Future<AppDatabase> openTenant(String tenantId) async {
    final database = await super.openTenant(tenantId);
    if (tenantId == gatedTenantId) {
      if (!openStarted.isCompleted) {
        openStarted.complete();
      }
      await finishOpening.future;
    }
    return database;
  }
}

AuthTokens _tokens({String? tenantId}) => AuthTokens(
  accessToken: 'access-token',
  refreshToken: 'refresh-token',
  expiresAt: DateTime.utc(2026, 12, 1),
  tenantId: tenantId,
);
