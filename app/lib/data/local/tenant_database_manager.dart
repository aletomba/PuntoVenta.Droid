import '../../core/tenant_id.dart';
import 'app_database.dart';

class TenantDatabaseManager {
  TenantDatabaseManager({
    AppDatabase Function(String tenantId)? databaseFactory,
  }) : _databaseFactory = databaseFactory ?? AppDatabase.forTenant;

  final AppDatabase Function(String tenantId) _databaseFactory;
  final Map<String, AppDatabase> _databases = {};
  final Set<String> _readyTenantIds = {};
  final Map<String, Future<AppDatabase>> _openingDatabases = {};

  Future<AppDatabase> openTenant(String tenantId) async {
    final normalizedId = normalizeTenantId(tenantId);
    final opening = _openingDatabases.putIfAbsent(
      normalizedId,
      () => _openTenant(normalizedId),
    );
    try {
      return await opening;
    } finally {
      if (identical(_openingDatabases[normalizedId], opening)) {
        _openingDatabases.remove(normalizedId);
      }
    }
  }

  AppDatabase databaseForTenant(String tenantId) {
    final normalizedId = normalizeTenantId(tenantId);
    final database = _databases[normalizedId];
    if (database == null || !_readyTenantIds.contains(normalizedId)) {
      throw StateError('La base local del comercio no está lista.');
    }
    return database;
  }

  Future<void> closeAll() async {
    final databases = _databases.values.toList();
    _databases.clear();
    _readyTenantIds.clear();
    _openingDatabases.clear();
    await Future.wait(databases.map((database) => database.close()));
  }

  Future<AppDatabase> _openTenant(String tenantId) async {
    final database = _databases.putIfAbsent(
      tenantId,
      () => _databaseFactory(tenantId),
    );
    await database.customSelect('SELECT 1').get();
    _readyTenantIds.add(tenantId);
    return database;
  }
}
