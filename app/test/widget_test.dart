import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:punto_venta/core/app.dart';
import 'package:punto_venta/core/providers.dart';

void main() {
  testWidgets('shows the POS home screen', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [tenantBootstrapProvider.overrideWith((ref) async {})],
        child: const PuntoVentaApp(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Punto de Venta'), findsOneWidget);
    expect(find.text('Nueva venta'), findsOneWidget);
    expect(find.text('Base de la aplicación lista'), findsOneWidget);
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
}
