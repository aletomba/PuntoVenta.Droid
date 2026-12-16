import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../core/providers.dart';
import '../../core/tenant_operation_coordinator.dart';
import '../local/app_database.dart';

class ProductsRepository {
  ProductsRepository(this._db, {this._tenantId, this._operationCoordinator});

  final AppDatabase _db;
  final String? _tenantId;
  final TenantOperationCoordinator? _operationCoordinator;
  final _uuid = const Uuid();

  Future<List<Product>> list() => _run(
    () =>
        (_db.select(_db.products)
              ..where((tbl) => tbl.isDeleted.equals(false))
              ..orderBy([(tbl) => OrderingTerm.asc(tbl.name)]))
            .get(),
  );

  Stream<List<Product>> watchAll() {
    return (_db.select(_db.products)
          ..where((tbl) => tbl.isDeleted.equals(false))
          ..orderBy([(tbl) => OrderingTerm.asc(tbl.name)]))
        .watch();
  }

  Future<Product?> findByBarcode(String barcode) => _run(
    () =>
        (_db.select(_db.products)..where(
              (tbl) =>
                  tbl.barcode.equals(barcode) & tbl.isDeleted.equals(false),
            ))
            .getSingleOrNull(),
  );

  Future<void> upsert({
    String? id,
    String? barcode,
    required String name,
    required int priceCents,
    required int stock,
  }) => _run(() async {
    final now = DateTime.now().toUtc();
    final productId = id ?? _uuid.v4();
    final normalizedBarcode = barcode?.trim().isEmpty == true
        ? null
        : barcode?.trim();

    await _db
        .into(_db.products)
        .insertOnConflictUpdate(
          ProductsCompanion(
            id: Value(productId),
            barcode: Value(normalizedBarcode),
            name: Value(name.trim()),
            priceCents: Value(priceCents),
            stock: Value(stock),
            updatedAt: Value(now),
            isDeleted: const Value(false),
          ),
        );
  });

  Future<Product> create({
    String? barcode,
    required String name,
    required int priceCents,
    required int stock,
  }) => _run(() async {
    final normalizedName = name.trim();
    if (normalizedName.isEmpty || normalizedName.length > 200) {
      throw const FormatException(
        'El nombre debe tener entre 1 y 200 caracteres.',
      );
    }
    if (priceCents < 0 || stock < 0) {
      throw const FormatException(
        'El precio y el stock no pueden ser negativos.',
      );
    }

    final normalizedBarcode = barcode?.trim();
    final barcodeValue = normalizedBarcode == null || normalizedBarcode.isEmpty
        ? null
        : normalizedBarcode;
    if (barcodeValue != null &&
        await (_db.select(_db.products)
                  ..where((tbl) => tbl.barcode.equals(barcodeValue)))
                .getSingleOrNull() !=
            null) {
      throw const FormatException('Ya existe un producto con ese código.');
    }

    final id = _uuid.v4();
    await _db
        .into(_db.products)
        .insert(
          ProductsCompanion.insert(
            id: id,
            barcode: Value(barcodeValue),
            name: normalizedName,
            priceCents: Value(priceCents),
            stock: Value(stock),
            updatedAt: DateTime.now().toUtc(),
          ),
        );
    return (_db.select(
      _db.products,
    )..where((tbl) => tbl.id.equals(id))).getSingle();
  });

  Future<void> softDelete(String id) => _run(() async {
    await (_db.update(_db.products)..where((tbl) => tbl.id.equals(id))).write(
      ProductsCompanion(
        isDeleted: const Value(true),
        updatedAt: Value(DateTime.now().toUtc()),
      ),
    );
  });

  Future<T> _run<T>(Future<T> Function() operation) {
    final coordinator = _operationCoordinator;
    final tenantId = _tenantId;
    if (coordinator == null || tenantId == null) {
      return operation();
    }
    return coordinator.run(tenantId, operation);
  }
}

final productsRepositoryProvider = Provider<ProductsRepository>((ref) {
  final db = ref.watch(appDatabaseProvider);
  return ProductsRepository(
    db,
    tenantId: ref.watch(activeTenantIdProvider),
    operationCoordinator: ref.watch(tenantOperationCoordinatorProvider),
  );
});

final productsListProvider = StreamProvider<List<Product>>((ref) {
  final repo = ref.watch(productsRepositoryProvider);
  return repo.watchAll();
});
