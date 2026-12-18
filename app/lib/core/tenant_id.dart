final _tenantIdPattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  caseSensitive: false,
);

bool isValidTenantId(String value) => _tenantIdPattern.hasMatch(value);

String normalizeTenantId(String value) {
  if (!isValidTenantId(value)) {
    throw FormatException('El identificador del comercio no es válido.');
  }
  return value.toLowerCase();
}
