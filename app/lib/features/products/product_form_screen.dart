import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/money.dart';
import '../../core/providers.dart';
import '../../core/tenant_operation_coordinator.dart';
import '../../data/local/app_database.dart';
import '../../data/products/products_repository.dart';
import '../scanner/scanner_screen.dart';

class ProductFormScreen extends ConsumerStatefulWidget {
  const ProductFormScreen({super.key, this.productId});

  final String? productId;

  @override
  ConsumerState<ProductFormScreen> createState() => _ProductFormScreenState();
}

class _ProductFormScreenState extends ConsumerState<ProductFormScreen> {
  final _formKey = GlobalKey<FormState>();
  final _barcodeController = TextEditingController();
  final _nameController = TextEditingController();
  final _priceController = TextEditingController();
  final _stockController = TextEditingController();

  Product? _existingProduct;
  bool _loading = false;
  late final String _tenantId;
  late final ProductsRepository _repository;

  @override
  void initState() {
    super.initState();
    _tenantId = ref.read(activeTenantIdProvider)!;
    _repository = ref.read(productsRepositoryProvider);
    if (widget.productId != null) {
      _loadProduct();
    }
  }

  Future<void> _loadProduct() async {
    final db = ref
        .read(tenantDatabaseManagerProvider)
        .databaseForTenant(_tenantId);
    final product = await (db.select(
      db.products,
    )..where((tbl) => tbl.id.equals(widget.productId!))).getSingleOrNull();
    if (product != null && mounted && _isTenantActive) {
      setState(() {
        _existingProduct = product;
        _barcodeController.text = product.barcode ?? '';
        _nameController.text = product.name;
        _priceController.text = formatMoneyCents(product.priceCents);
        _stockController.text = product.stock.toString();
      });
    }
  }

  @override
  void dispose() {
    _barcodeController.dispose();
    _nameController.dispose();
    _priceController.dispose();
    _stockController.dispose();
    super.dispose();
  }

  Future<void> _scanBarcode() async {
    final code = await Navigator.of(
      context,
    ).push<String>(MaterialPageRoute(builder: (_) => const ScannerScreen()));
    if (code != null && mounted && _isTenantActive) {
      _barcodeController.text = code;
    }
  }

  bool get _isTenantActive => ref.read(activeTenantIdProvider) == _tenantId;

  int _parseStock(String text) {
    return int.tryParse(text.trim()) ?? 0;
  }

  Future<void> _save() async {
    if (!_isTenantActive || !_formKey.currentState!.validate()) {
      return;
    }

    setState(() => _loading = true);
    try {
      await _repository.upsert(
        id: _existingProduct?.id,
        barcode: _barcodeController.text,
        name: _nameController.text,
        priceCents: parseMoneyToCents(_priceController.text)!,
        stock: _parseStock(_stockController.text),
      );
      if (mounted) {
        context.pop();
      }
    } on TenantOperationCancelledException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Se canceló porque cambió el comercio; no se guardaron los cambios.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _delete() async {
    final product = _existingProduct;
    if (product == null || !_isTenantActive) {
      return;
    }

    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Eliminar producto'),
        content: const Text('Se marcará como eliminado (borrado lógico).'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Eliminar'),
          ),
        ],
      ),
    );

    if (confirm != true || !mounted || !_isTenantActive) {
      return;
    }

    setState(() => _loading = true);
    try {
      await _repository.softDelete(product.id);
      if (mounted) {
        context.pop();
      }
    } on TenantOperationCancelledException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Se canceló porque cambió el comercio; no se eliminó el producto.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isEditing = _existingProduct != null;

    return Scaffold(
      appBar: AppBar(
        title: Text(isEditing ? 'Editar producto' : 'Nuevo producto'),
        actions: [
          if (isEditing)
            IconButton(
              onPressed: _loading ? null : _delete,
              icon: const Icon(Icons.delete_outline),
            ),
        ],
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            TextFormField(
              controller: _barcodeController,
              decoration: InputDecoration(
                labelText: 'Código de barras (opcional)',
                suffixIcon: IconButton(
                  icon: const Icon(Icons.qr_code_scanner),
                  onPressed: _scanBarcode,
                  tooltip: 'Escanear código',
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _nameController,
              decoration: const InputDecoration(labelText: 'Nombre *'),
              textCapitalization: TextCapitalization.sentences,
              validator: (value) {
                if (value == null || value.trim().isEmpty) {
                  return 'Ingresá un nombre';
                }
                if (value.trim().length > 200) {
                  return 'Máximo 200 caracteres';
                }
                return null;
              },
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _priceController,
              decoration: const InputDecoration(
                labelText: 'Precio *',
                prefixText: '\$ ',
              ),
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]')),
              ],
              validator: (value) {
                if (value == null || value.trim().isEmpty) {
                  return 'Ingresá un precio';
                }
                if (parseMoneyToCents(value) == null) {
                  return 'Precio inválido';
                }
                return null;
              },
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _stockController,
              decoration: const InputDecoration(labelText: 'Stock *'),
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              validator: (value) {
                if (value == null || value.trim().isEmpty) {
                  return 'Ingresá el stock';
                }
                final parsed = int.tryParse(value.trim());
                if (parsed == null || parsed < 0) {
                  return 'Stock inválido';
                }
                return null;
              },
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: _loading ? null : _save,
              icon: const Icon(Icons.save),
              label: Text(_loading ? 'Guardando...' : 'Guardar'),
            ),
          ],
        ),
      ),
    );
  }
}
