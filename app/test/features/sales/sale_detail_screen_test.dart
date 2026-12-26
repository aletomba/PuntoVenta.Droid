import 'package:drift/native.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:punto_venta/core/providers.dart';
import 'package:punto_venta/data/auth/auth_repository.dart';
import 'package:punto_venta/data/local/app_database.dart';
import 'package:punto_venta/data/sales/sales_repository.dart';
import 'package:punto_venta/features/sales/cart_provider.dart';
import 'package:punto_venta/features/sales/sale_detail_screen.dart';
import 'package:punto_venta/features/sales/cash_close_screen.dart';
import 'package:punto_venta/features/sales/sales_history_screen.dart';

void main() {
  testWidgets(
    'Admin can void a sale from its detail and the record stays local',
    (tester) async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final repository = SalesRepository(database);
      final saleId = await repository.createSale(
        cart: const CartState(
          items: [
            CartItem(
              id: 'free-line',
              description: 'Bolsa',
              unitPriceCents: 50,
              quantity: 1,
            ),
          ],
        ),
        paymentMethod: 'cash',
        userId: 'cashier-user',
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(database),
            authSessionProvider.overrideWith(
              (ref) async =>
                  const AuthSession(userId: 'admin-user', role: AuthRole.admin),
            ),
          ],
          child: MaterialApp(home: SaleDetailScreen(saleId: saleId)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Anular venta'), findsOneWidget);
      await tester.tap(find.text('Anular venta'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), 'Error de carga');
      await tester.tap(find.text('Anular'));
      await tester.pumpAndSettle();

      final sale = await (database.select(
        database.sales,
      )..where((candidate) => candidate.id.equals(saleId))).getSingle();
      expect(sale.status, 'voided');
      expect(sale.voidReason, 'Error de carga');
      expect(sale.synced, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await database.close();
    },
  );

  testWidgets('Cajero cannot see the local void action', (tester) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final repository = SalesRepository(database);
    final saleId = await repository.createSale(
      cart: const CartState(
        items: [
          CartItem(
            id: 'free-line',
            description: 'Bolsa',
            unitPriceCents: 50,
            quantity: 1,
          ),
        ],
      ),
      paymentMethod: 'cash',
      userId: 'cashier-user',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(database),
          authSessionProvider.overrideWith(
            (ref) async => const AuthSession(
              userId: 'cashier-user',
              role: AuthRole.cashier,
            ),
          ),
        ],
        child: MaterialApp(home: SaleDetailScreen(saleId: saleId)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Anular venta'), findsNothing);
    expect(find.text('Solo Admin puede anular ventas.'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await database.close();
  });

  testWidgets('Cajero cannot open the cash close screen', (tester) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(database),
          authSessionProvider.overrideWith(
            (ref) async => const AuthSession(
              userId: 'cashier-user',
              role: AuthRole.cashier,
            ),
          ),
        ],
        child: const MaterialApp(home: CashCloseScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('Solo Admin puede ver el cierre de caja.'),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await database.close();
  });

  testWidgets('Admin can open the cash close screen', (tester) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(database),
        authSessionProvider.overrideWith(
          (ref) async =>
              const AuthSession(userId: 'admin-user', role: AuthRole.admin),
        ),
      ],
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: CashCloseScreen()),
      ),
    );
    for (var attempt = 0; attempt < 10; attempt++) {
      if (find.text('Total del día').evaluate().isNotEmpty) {
        break;
      }
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(find.text('Total del día'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
    await tester.pump(const Duration(milliseconds: 100));
    await database.close();
  });

  testWidgets('unknown session cannot see any history sales', (tester) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    await (database
        .into(database.sales)
        .insert(
          SalesCompanion.insert(
            id: 'hidden-sale',
            userId: const Value('cashier-user'),
            date: DateTime.utc(2026, 1, 1),
            totalCents: 100,
            paymentMethod: 'cash',
            status: 'active',
          ),
        ));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(database),
          authSessionProvider.overrideWith(
            (ref) async => const AuthSession(
              userId: 'unknown-user',
              role: AuthRole.unknown,
            ),
          ),
        ],
        child: const MaterialApp(home: SalesHistoryScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        'No se pudo cargar el historial: '
        'No se pudo verificar el rol para cargar el historial.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('hidden-sale'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await database.close();
  });

  testWidgets('history shows an error when session verification fails', (
    tester,
  ) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(database),
          authSessionProvider.overrideWith((ref) async {
            throw const AuthException('No se pudo verificar la sesión.');
          }),
        ],
        child: const MaterialApp(home: SalesHistoryScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining(
        'No se pudo cargar el historial: '
        'No se pudo verificar la sesión.',
      ),
      findsOneWidget,
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await database.close();
  });

  testWidgets('cashier cannot open another cashier sale detail', (
    tester,
  ) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    await (database
        .into(database.sales)
        .insert(
          SalesCompanion.insert(
            id: 'other-sale',
            userId: const Value('other-user'),
            date: DateTime.utc(2026, 1, 1),
            totalCents: 100,
            paymentMethod: 'cash',
            status: 'active',
          ),
        ));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(database),
          authSessionProvider.overrideWith(
            (ref) async => const AuthSession(
              userId: 'cashier-user',
              role: AuthRole.cashier,
            ),
          ),
        ],
        child: const MaterialApp(home: SaleDetailScreen(saleId: 'other-sale')),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('La venta no existe.'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await database.close();
  });
}
