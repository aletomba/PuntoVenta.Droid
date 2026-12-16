import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:punto_venta/data/local/app_database.dart';
import 'package:punto_venta/data/local/tenant_database_manager.dart';

void main() {
  test(
    'keeps tenant databases separate from each other and legacy data',
    () async {
      final legacyDatabase = AppDatabase.forTesting(NativeDatabase.memory());
      final databaseManager = TenantDatabaseManager(
        databaseFactory: (_) => AppDatabase.forTesting(NativeDatabase.memory()),
      );
      const tenantA = 'c3e6620a-7fd0-43eb-9fc9-a6de068304d9';
      const tenantB = '48f2c235-5305-47e1-a0a2-93e29f5a1c12';

      await legacyDatabase
          .into(legacyDatabase.localSettings)
          .insert(
            LocalSettingsCompanion.insert(key: 'legacy', value: 'untouched'),
          );
      final databaseA = await databaseManager.openTenant(tenantA);
      await databaseA
          .into(databaseA.products)
          .insert(
            ProductsCompanion.insert(
              id: 'product-a',
              name: 'Producto A',
              updatedAt: DateTime.utc(2026, 12, 1),
            ),
          );

      final databaseB = await databaseManager.openTenant(tenantB);

      expect(identical(databaseA, databaseB), isFalse);
      expect((await databaseB.select(databaseB.products).get()), isEmpty);
      expect(
        (await databaseManager
                .databaseForTenant(tenantA)
                .select(databaseA.products)
                .get())
            .single
            .name,
        'Producto A',
      );
      expect(
        (await legacyDatabase.select(legacyDatabase.localSettings).get())
            .single
            .value,
        'untouched',
      );

      await databaseManager.closeAll();
      await legacyDatabase.close();
    },
  );

  test('rejects invalid tenant IDs before creating a database', () async {
    var factoryCalls = 0;
    final databaseManager = TenantDatabaseManager(
      databaseFactory: (_) {
        factoryCalls++;
        return AppDatabase.forTesting(NativeDatabase.memory());
      },
    );

    await expectLater(
      databaseManager.openTenant('not-a-guid'),
      throwsA(isA<FormatException>()),
    );
    expect(factoryCalls, 0);

    await databaseManager.closeAll();
  });
}
