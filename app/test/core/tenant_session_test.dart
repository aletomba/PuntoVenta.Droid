import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:punto_venta/core/providers.dart';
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

AuthTokens _tokens({String? tenantId}) => AuthTokens(
  accessToken: 'access-token',
  refreshToken: 'refresh-token',
  expiresAt: DateTime.utc(2026, 12, 1),
  tenantId: tenantId,
);
