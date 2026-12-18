import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../data/auth/auth_repository.dart';
import '../data/local/app_database.dart';
import '../data/local/tenant_database_manager.dart';
import 'tenant_operation_coordinator.dart';
import 'tenant_id.dart';

const _apiBaseUrl = String.fromEnvironment(
  'API_BASE_URL',
  defaultValue: 'http://10.0.2.2:4010',
);

final apiClientProvider = Provider<Dio>((ref) {
  return Dio(BaseOptions(baseUrl: _apiBaseUrl));
});

final secureStorageProvider = Provider<FlutterSecureStorage>((ref) {
  return const FlutterSecureStorage();
});

final authTokenStoreProvider = Provider<AuthTokenStore>((ref) {
  return SecureAuthTokenStore(
    FlutterSecureAuthTokenStorage(ref.watch(secureStorageProvider)),
  );
});

final tenantDatabaseManagerProvider = Provider<TenantDatabaseManager>((ref) {
  final manager = TenantDatabaseManager();
  ref.onDispose(() {
    unawaited(manager.closeAll());
  });
  return manager;
});

final tenantOperationCoordinatorProvider = Provider<TenantOperationCoordinator>(
  (ref) => TenantOperationCoordinator(),
);

final authRepositoryProvider = Provider<AuthRepository>((ref) {
  final databaseManager = ref.watch(tenantDatabaseManagerProvider);
  return AuthRepository(
    ref.watch(apiClientProvider),
    ref.watch(authTokenStoreProvider),
    prepareTenant: (tenantId) async {
      await databaseManager.openTenant(tenantId);
    },
    commitTenantSession: (tenantId, persist) {
      return ref
          .read(activeTenantIdProvider.notifier)
          .commitTenantSession(tenantId, persist);
    },
  );
});

final authSessionProvider = FutureProvider<AuthSession?>((ref) {
  return ref.watch(authRepositoryProvider).currentSession();
});

class ActiveTenantIdNotifier extends Notifier<String?> {
  int _sessionRevision = 0;

  @override
  String? build() => null;

  int get sessionRevision => _sessionRevision;

  Future<void> activateVerifiedTenant(
    String tenantId, {
    int? expectedSessionRevision,
    Future<void> Function()? prepare,
  }) async {
    final normalizedId = normalizeTenantId(tenantId);
    final databaseManager = ref.read(tenantDatabaseManagerProvider);
    await ref
        .read(tenantOperationCoordinatorProvider)
        .switchTenant(
          currentTenantId: () => state,
          targetTenantId: normalizedId,
          canActivate: () =>
              expectedSessionRevision == null ||
              expectedSessionRevision == _sessionRevision,
          prepare: () async {
            await prepare?.call();
            databaseManager.databaseForTenant(normalizedId);
          },
          activate: () {
            state = normalizedId;
            _sessionRevision++;
          },
        );
  }

  Future<bool> commitTenantSession(
    String tenantId,
    Future<bool> Function() persist,
  ) async {
    final normalizedId = normalizeTenantId(tenantId);
    ref.read(tenantDatabaseManagerProvider).databaseForTenant(normalizedId);
    var saved = false;
    await ref
        .read(tenantOperationCoordinatorProvider)
        .switchTenant(
          currentTenantId: () => state,
          targetTenantId: normalizedId,
          activate: () async {
            saved = await persist();
            if (saved) {
              state = normalizedId;
              _sessionRevision++;
            }
          },
        );
    return saved;
  }
}

final activeTenantIdProvider =
    NotifierProvider<ActiveTenantIdNotifier, String?>(
      ActiveTenantIdNotifier.new,
    );

final tenantBootstrapProvider = FutureProvider<void>((ref) async {
  final activeTenant = ref.read(activeTenantIdProvider.notifier);
  final sessionRevision = activeTenant.sessionRevision;
  final tokens = await ref.watch(authRepositoryProvider).loadSavedTokens();
  if (activeTenant.sessionRevision != sessionRevision) {
    return;
  }
  final tenantId = tokens?.tenantId;
  if (tenantId == null) {
    return;
  }

  await activeTenant.activateVerifiedTenant(
    tenantId,
    expectedSessionRevision: sessionRevision,
    prepare: () async {
      await ref.read(tenantDatabaseManagerProvider).openTenant(tenantId);
    },
  );
});

final appDatabaseProvider = Provider<AppDatabase>((ref) {
  final tenantId = ref.watch(activeTenantIdProvider);
  if (tenantId == null) {
    throw StateError('No hay un comercio autenticado y verificado.');
  }
  return ref.watch(tenantDatabaseManagerProvider).databaseForTenant(tenantId);
});
