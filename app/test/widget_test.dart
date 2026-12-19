import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:punto_venta/core/app.dart';
import 'package:punto_venta/core/providers.dart';
import 'package:punto_venta/core/tenant_operation_coordinator.dart';
import 'package:punto_venta/data/auth/auth_repository.dart';
import 'package:punto_venta/data/local/app_database.dart';
import 'package:punto_venta/data/local/tenant_database_manager.dart';
import 'package:punto_venta/features/auth/login_screen.dart';
import 'package:punto_venta/features/products/product_form_screen.dart';

void main() {
  testWidgets('shows the POS home screen', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          tenantBootstrapProvider.overrideWith((ref) async {}),
          authSessionProvider.overrideWith(
            (ref) async =>
                const AuthSession(userId: 'admin-user', role: AuthRole.admin),
          ),
        ],
        child: const PuntoVentaApp(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Punto de Venta'), findsOneWidget);
    expect(find.text('Nueva venta'), findsOneWidget);
    expect(find.text('Base de la aplicación lista'), findsOneWidget);
    expect(find.text('Historial de ventas'), findsOneWidget);
    expect(find.text('Cierre de caja'), findsOneWidget);
  });

  testWidgets('opens the login form from the POS home screen', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [tenantBootstrapProvider.overrideWith((ref) async {})],
        child: const PuntoVentaApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Iniciar sesión'));
    await tester.pumpAndSettle();

    expect(find.text('Correo electrónico'), findsOneWidget);
    expect(find.text('Contraseña'), findsOneWidget);
    expect(find.text('Ingresar'), findsOneWidget);
  });

  testWidgets('redirects to home when a protected route has no tenant', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [tenantBootstrapProvider.overrideWith((ref) async {})],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const PuntoVentaApp(),
      ),
    );
    await tester.pumpAndSettle();

    container.read(routerProvider).go('/products');
    await tester.pumpAndSettle();

    expect(find.text('Punto de Venta'), findsOneWidget);
    expect(find.text('Sin productos. Agregá uno con el botón +'), findsNothing);
  });

  testWidgets('waits for tenant A operations before activating B', (
    tester,
  ) async {
    final apiAdapter = _PendingLoginAdapter();
    final apiClient = Dio(BaseOptions(baseUrl: 'https://api.example.test'))
      ..httpClientAdapter = apiAdapter;
    final tokenStore = _MemoryAuthTokenStore(_tokens(_tenantA));
    final operationCoordinator = TenantOperationCoordinator();
    final databaseManager = TenantDatabaseManager(
      databaseFactory: (_) => AppDatabase.forTesting(NativeDatabase.memory()),
    );
    final container = ProviderContainer(
      overrides: [
        apiClientProvider.overrideWithValue(apiClient),
        authTokenStoreProvider.overrideWithValue(tokenStore),
        tenantDatabaseManagerProvider.overrideWithValue(databaseManager),
        tenantOperationCoordinatorProvider.overrideWithValue(
          operationCoordinator,
        ),
        tenantBootstrapProvider.overrideWith((ref) async {}),
      ],
    );
    final databaseA = await databaseManager.openTenant(_tenantA);
    await container
        .read(activeTenantIdProvider.notifier)
        .activateVerifiedTenant(_tenantA);
    final activatedTenant = Completer<void>();
    final activeTenantSubscription = container.listen(activeTenantIdProvider, (
      previous,
      next,
    ) {
      if (next == _tenantB && !activatedTenant.isCompleted) {
        activatedTenant.complete();
      }
    });
    addTearDown(() async {
      activeTenantSubscription.close();
      container.dispose();
      await databaseManager.closeAll();
      apiClient.close(force: true);
    });

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const PuntoVentaApp(),
      ),
    );
    await tester.pumpAndSettle();
    expect(container.read(activeTenantIdProvider), _tenantA);

    container.read(routerProvider).go('/products/new');
    await tester.pumpAndSettle();
    expect(find.byType(ProductFormScreen), findsOneWidget);
    await tester.enterText(
      find
          .descendant(
            of: find.byType(ProductFormScreen),
            matching: find.byType(TextFormField),
          )
          .at(1),
      'Draft from A',
    );

    final operationStarted = Completer<void>();
    final finishOperation = Completer<void>();
    final operationFinished = Completer<void>();
    final pendingAOperation = operationCoordinator.run(_tenantA, () async {
      operationStarted.complete();
      await finishOperation.future;
      await databaseA
          .into(databaseA.products)
          .insert(
            ProductsCompanion.insert(
              id: 'pending-a-operation',
              name: 'Operation from A',
              updatedAt: DateTime.utc(2026, 12, 9),
            ),
          );
      operationFinished.complete();
    });
    await operationStarted.future;

    container.read(routerProvider).push('/login');
    await tester.pumpAndSettle();
    final loginFields = find.descendant(
      of: find.byType(LoginScreen),
      matching: find.byType(TextFormField),
    );
    await tester.enterText(loginFields.at(0), 'user@example.test');
    await tester.enterText(loginFields.at(1), 'password');
    await tester.tap(find.text('Ingresar'));
    await tester.pump();
    for (
      var attempt = 0;
      attempt < 10 && !apiAdapter.loginStarted.isCompleted;
      attempt++
    ) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(apiAdapter.loginStarted.isCompleted, isTrue);

    container.read(routerProvider).pop();
    await tester.pumpAndSettle();
    expect(find.text('Ingresar'), findsNothing);
    expect(find.byType(ProductFormScreen), findsOneWidget);

    apiAdapter.loginResponse.complete(
      ResponseBody.fromString(
        jsonEncode({
          'accessToken': 'tenant-b-access-token',
          'refreshToken': 'tenant-b-refresh-token',
          'expiresAt': '2026-12-10T00:00:00Z',
        }),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      ),
    );
    for (
      var attempt = 0;
      attempt < 10 && !apiAdapter.sessionStarted.isCompleted;
      attempt++
    ) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(apiAdapter.sessionStarted.isCompleted, isTrue);
    for (var attempt = 0; attempt < 10; attempt++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(tokenStore.savedTokens?.tenantId, _tenantA);
    expect(container.read(activeTenantIdProvider), _tenantA);

    finishOperation.complete();
    for (
      var attempt = 0;
      attempt < 10 && !operationFinished.isCompleted;
      attempt++
    ) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(operationFinished.isCompleted, isTrue);
    await pendingAOperation;
    for (
      var attempt = 0;
      attempt < 20 && !activatedTenant.isCompleted;
      attempt++
    ) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(activatedTenant.isCompleted, isTrue);
    await tester.pumpAndSettle();

    expect(tokenStore.savedTokens?.tenantId, _tenantB);
    expect(container.read(activeTenantIdProvider), _tenantB);
    expect(find.byType(ProductFormScreen), findsNothing);
    expect(
      (await databaseA.select(databaseA.products).get()).single.name,
      'Operation from A',
    );
    final databaseB = databaseManager.databaseForTenant(_tenantB);
    expect((await databaseB.select(databaseB.products).get()), isEmpty);
    expect(identical(container.read(appDatabaseProvider), databaseA), isFalse);
    expect(
      identical(
        container.read(appDatabaseProvider),
        databaseManager.databaseForTenant(_tenantB),
      ),
      isTrue,
    );
  });
}

const _tenantA = 'c3e6620a-7fd0-43eb-9fc9-a6de068304d9';
const _tenantB = '48f2c235-5305-47e1-a0a2-93e29f5a1c12';

class _MemoryAuthTokenStore implements AuthTokenStore {
  _MemoryAuthTokenStore(this.savedTokens);

  AuthTokens? savedTokens;
  var _attemptId = 0;

  @override
  Future<int> beginAttempt() async => ++_attemptId;

  @override
  Future<AuthTokens?> load() async => savedTokens;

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
    return isCurrent();
  }
}

AuthTokens _tokens(String tenantId) => AuthTokens(
  accessToken: '$tenantId-access-token',
  refreshToken: '$tenantId-refresh-token',
  expiresAt: DateTime.utc(2026, 12, 10),
  tenantId: tenantId,
);

class _PendingLoginAdapter implements HttpClientAdapter {
  final loginStarted = Completer<void>();
  final loginResponse = Completer<ResponseBody>();
  final sessionStarted = Completer<void>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    if (options.path == '/auth/login') {
      loginStarted.complete();
      return loginResponse.future;
    }
    if (options.path == '/auth/session') {
      sessionStarted.complete();
      return Future.value(
        ResponseBody.fromString(
          jsonEncode({'tenantId': _tenantB}),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          },
        ),
      );
    }

    throw StateError('Unexpected API request: ${options.path}');
  }

  @override
  void close({bool force = false}) {}
}
