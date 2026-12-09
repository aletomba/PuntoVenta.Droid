import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../data/auth/auth_repository.dart';
import '../data/local/app_database.dart';
import '../data/local/tenant_database_manager.dart';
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

final authRepositoryProvider = Provider<AuthRepository>((ref) {
  final databaseManager = ref.watch(tenantDatabaseManagerProvider);
  return AuthRepository(
    ref.watch(apiClientProvider),
    ref.watch(authTokenStoreProvider),
    prepareTenant: (tenantId) async {
      await databaseManager.openTenant(tenantId);
    },
    onTenantActivated: (tenantId) {
      ref
          .read(activeTenantIdProvider.notifier)
          .activateVerifiedTenant(tenantId);
    },
  );
});

class ActiveTenantIdNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  void activateVerifiedTenant(String tenantId) {
    final normalizedId = normalizeTenantId(tenantId);
    ref.read(tenantDatabaseManagerProvider).databaseForTenant(normalizedId);
    state = normalizedId;
  }
}

final activeTenantIdProvider =
    NotifierProvider<ActiveTenantIdNotifier, String?>(
      ActiveTenantIdNotifier.new,
    );

final tenantBootstrapProvider = FutureProvider<void>((ref) async {
  final tokens = await ref.watch(authRepositoryProvider).loadSavedTokens();
  final tenantId = tokens?.tenantId;
  if (tenantId == null) {
    return;
  }

  await ref.read(tenantDatabaseManagerProvider).openTenant(tenantId);
  ref.read(activeTenantIdProvider.notifier).activateVerifiedTenant(tenantId);
});

final appDatabaseProvider = Provider<AppDatabase>((ref) {
  final tenantId = ref.watch(activeTenantIdProvider);
  if (tenantId == null) {
    throw StateError('No hay un comercio autenticado y verificado.');
  }
  return ref.watch(tenantDatabaseManagerProvider).databaseForTenant(tenantId);
});
