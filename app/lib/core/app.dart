import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'providers.dart';
import '../features/auth/login_screen.dart';
import '../data/auth/auth_repository.dart';
import '../features/products/product_form_screen.dart';
import '../features/products/products_list_screen.dart';
import '../features/sales/cash_close_screen.dart';
import '../features/sales/checkout_screen.dart';
import '../features/sales/sale_detail_screen.dart';
import '../features/sales/new_sale_screen.dart';
import '../features/sales/sales_history_screen.dart';
import '../features/scanner/scanner_screen.dart';

final routerProvider = Provider<GoRouter>((ref) {
  final router = GoRouter(
    redirect: (context, state) async {
      final path = state.matchedLocation;
      if (path == '/cash-close') {
        final session = await ref.read(authSessionProvider.future);
        if (session?.role != AuthRole.admin) {
          return '/';
        }
      }
      final requiresTenant =
          path.startsWith('/sales') || path.startsWith('/products');
      if (!requiresTenant) {
        return null;
      }

      final bootstrap = ref.read(tenantBootstrapProvider);
      if (bootstrap.isLoading || ref.read(activeTenantIdProvider) == null) {
        return '/';
      }
      return null;
    },
    routes: [
      GoRoute(path: '/', builder: (context, state) => const HomeScreen()),
      GoRoute(path: '/login', builder: (context, state) => const LoginScreen()),
      GoRoute(
        path: '/sales/history',
        builder: (context, state) => const SalesHistoryScreen(),
      ),
      GoRoute(
        path: '/sales/detail/:id',
        builder: (context, state) {
          final saleId = state.pathParameters['id']!;
          return SaleDetailScreen(saleId: saleId);
        },
      ),
      GoRoute(
        path: '/cash-close',
        builder: (context, state) => const CashCloseScreen(),
      ),
      GoRoute(
        path: '/sales/new',
        builder: (context, state) => const NewSaleScreen(),
      ),
      GoRoute(
        path: '/sales/checkout',
        builder: (context, state) => const CheckoutScreen(),
      ),
      GoRoute(
        path: '/sales/scan',
        builder: (context, state) => const ScannerScreen(),
      ),
      GoRoute(
        path: '/scan',
        builder: (context, state) => const ScannerScreen(),
      ),
      GoRoute(
        path: '/products',
        builder: (context, state) => const ProductsListScreen(),
      ),
      GoRoute(
        path: '/products/new',
        builder: (context, state) => const ProductFormScreen(),
      ),
      GoRoute(
        path: '/products/:id',
        builder: (context, state) {
          final id = state.pathParameters['id']!;
          return ProductFormScreen(productId: id);
        },
      ),
    ],
  );
  ref.onDispose(router.dispose);
  return router;
});

class PuntoVentaApp extends ConsumerWidget {
  const PuntoVentaApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen(activeTenantIdProvider, (previousTenantId, tenantId) {
      if (previousTenantId != null &&
          tenantId != null &&
          previousTenantId != tenantId) {
        ref.read(routerProvider).go('/');
      }
    });

    return MaterialApp.router(
      title: 'Punto de Venta',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
        useMaterial3: true,
      ),
      routerConfig: ref.watch(routerProvider),
    );
  }
}

class HomeScreen extends ConsumerWidget {
  const HomeScreen({super.key});

  Future<void> _openScanner(BuildContext context) async {
    final code = await context.push<String>('/scan');
    if (code == null || !context.mounted) {
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('Código escaneado: $code')));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bootstrap = ref.watch(tenantBootstrapProvider);
    final tenantId = ref.watch(activeTenantIdProvider);
    final hasTenant = tenantId != null;
    final session = ref.watch(authSessionProvider).asData?.value;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Punto de Venta'),
        actions: [
          IconButton(
            tooltip: hasTenant ? 'Cambiar comercio' : 'Iniciar sesión',
            onPressed: bootstrap.isLoading
                ? null
                : () => context.push('/login'),
            icon: Icon(hasTenant ? Icons.swap_horiz : Icons.login),
          ),
        ],
      ),
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FilledButton.icon(
              onPressed: hasTenant ? () => context.push('/sales/new') : null,
              icon: const Icon(Icons.point_of_sale),
              label: const Text('Nueva venta'),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: () => _openScanner(context),
              icon: const Icon(Icons.qr_code_scanner),
              label: const Text('Escanear código'),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: hasTenant ? () => context.push('/products') : null,
              icon: const Icon(Icons.inventory_2_outlined),
              label: const Text('Productos'),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: () => context.push('/sales/history'),
              icon: const Icon(Icons.receipt_long),
              label: const Text('Historial de ventas'),
            ),
            const SizedBox(height: 12),
            if (session?.role == AuthRole.admin) ...[
              OutlinedButton.icon(
                onPressed: () => context.push('/cash-close'),
                icon: const Icon(Icons.point_of_sale),
                label: const Text('Cierre de caja'),
              ),
              const SizedBox(height: 12),
            ],
            const SizedBox(height: 16),
            if (hasTenant)
              Text('Comercio verificado: $tenantId')
            else if (bootstrap.isLoading)
              const CircularProgressIndicator()
            else if (bootstrap.hasError) ...[
              const Text(
                'No se pudo restaurar la sesión del comercio. '
                'Los datos antiguos siguen aislados.',
                textAlign: TextAlign.center,
              ),
              TextButton(
                onPressed: () => ref.invalidate(tenantBootstrapProvider),
                child: const Text('Reintentar'),
              ),
            ] else
              const Text(
                'Inicia sesión con conexión para seleccionar un comercio. '
                'Los datos antiguos permanecen aislados.',
                textAlign: TextAlign.center,
              ),
            const SizedBox(height: 8),
            const Text('Base de la aplicación lista'),
          ],
        ),
      ),
    );
  }
}
