import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:punto_venta/core/providers.dart';
import 'package:punto_venta/data/auth/auth_repository.dart';
import 'package:punto_venta/data/local/app_database.dart';
import 'package:punto_venta/data/sales/sales_repository.dart';
import 'package:punto_venta/features/sales/cart_provider.dart';
import 'package:punto_venta/features/sales/checkout_screen.dart';

void main() {
  testWidgets('checkout does not save a sale when session verification fails', (
    tester,
  ) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeTenantIdProvider.overrideWith(_TestActiveTenantIdNotifier.new),
          appDatabaseProvider.overrideWithValue(database),
          salesRepositoryProvider.overrideWithValue(SalesRepository(database)),
          cartProvider.overrideWith(_TestCartNotifier.new),
          authSessionProvider.overrideWith((ref) async {
            throw const AuthException('No se pudo verificar la sesión.');
          }),
        ],
        child: const MaterialApp(home: CheckoutScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Confirmar venta'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('No se pudo verificar la sesión.'), findsOneWidget);
    expect(await database.select(database.sales).get(), isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await database.close();
  });
}

class _TestActiveTenantIdNotifier extends ActiveTenantIdNotifier {
  @override
  String? build() => 'test-tenant';
}

class _TestCartNotifier extends CartNotifier {
  @override
  CartState build() => const CartState(
    items: [
      CartItem(
        id: 'test-item',
        description: 'Producto de prueba',
        unitPriceCents: 100,
        quantity: 1,
      ),
    ],
  );
}
