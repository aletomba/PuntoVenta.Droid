import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/tenant_id.dart';

class AuthException implements Exception {
  const AuthException(this.message);

  final String message;

  @override
  String toString() => message;
}

class AuthTokens {
  const AuthTokens({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
    this.tenantId,
  });

  factory AuthTokens.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const AuthException('La respuesta de autenticación no es válida.');
    }

    final accessToken = json['accessToken'];
    final refreshToken = json['refreshToken'];
    final expiresAtValue = json['expiresAt'];
    final tenantIdValue = json['tenantId'];
    final expiresAt = expiresAtValue is String
        ? DateTime.tryParse(expiresAtValue)
        : null;
    if (accessToken is! String ||
        accessToken.trim().isEmpty ||
        refreshToken is! String ||
        refreshToken.trim().isEmpty ||
        expiresAt == null ||
        (tenantIdValue != null &&
            (tenantIdValue is! String || !isValidTenantId(tenantIdValue)))) {
      throw const AuthException('La respuesta de autenticación no es válida.');
    }

    return AuthTokens(
      accessToken: accessToken,
      refreshToken: refreshToken,
      expiresAt: expiresAt.toUtc(),
      tenantId: tenantIdValue as String?,
    );
  }

  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;
  final String? tenantId;

  AuthTokens withTenantId(String value) => AuthTokens(
    accessToken: accessToken,
    refreshToken: refreshToken,
    expiresAt: expiresAt,
    tenantId: normalizeTenantId(value),
  );

  Map<String, Object> toJson() {
    final json = <String, Object>{
      'accessToken': accessToken,
      'refreshToken': refreshToken,
      'expiresAt': expiresAt.toUtc().toIso8601String(),
    };
    if (tenantId != null) {
      json['tenantId'] = tenantId!;
    }
    return json;
  }
}

enum AuthRole { admin, cashier, unknown }

class AuthSession {
  const AuthSession({required this.userId, required this.role});

  final String userId;
  final AuthRole role;
}

abstract interface class AuthTokenStore {
  Future<int> beginAttempt();
  Future<AuthTokens?> load();
  Future<bool> saveIfCurrent(
    AuthTokens tokens,
    int attemptId,
    bool Function() isCurrent,
  );
}

abstract interface class AuthTokenStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

class FlutterSecureAuthTokenStorage implements AuthTokenStorage {
  FlutterSecureAuthTokenStorage(this._storage);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
}

class SecureAuthTokenStore implements AuthTokenStore {
  SecureAuthTokenStore(this._storage);

  static const _tokensKey = 'auth.tokens';
  static const _activeKey = 'auth.tokens.active';
  static const _transactionKey = 'auth.tokens.transaction';
  static const _slotAKey = 'auth.tokens.a';
  static const _slotBKey = 'auth.tokens.b';
  static const _attemptStateKey = 'auth.tokens.attempt_state';
  static const _invalidationJournalKey = 'auth.tokens.invalidation_journal';

  final AuthTokenStorage _storage;
  int? _inFlightAttemptId;
  Future<void> _attemptRegistrationQueue = Future<void>.value();
  Future<void> _storageOperationQueue = Future<void>.value();

  @override
  Future<int> beginAttempt() async {
    final inFlightAttemptId = _inFlightAttemptId;

    final previousRegistration = _attemptRegistrationQueue;
    final completedRegistration = Completer<void>();
    _attemptRegistrationQueue = completedRegistration.future;

    try {
      await previousRegistration;
      return await _runStorageOperation(() async {
        try {
          final attemptState = await _readAttemptState();
          final attemptId = attemptState.lastAttemptId + 1;
          final invalidatedAttempts = {...attemptState.invalidatedAttempts};
          if (inFlightAttemptId != null) {
            invalidatedAttempts.add(inFlightAttemptId);
            final invalidationJournal = await _readInvalidationJournal();
            invalidationJournal.add(inFlightAttemptId);
            try {
              await _writeInvalidationJournal(invalidationJournal);
            } on PlatformException {
              // The attempt state below is a second durable record of invalidation.
            }
          }

          try {
            await _writeAttemptState(
              lastAttemptId: attemptId,
              invalidatedAttempts: invalidatedAttempts,
            );
          } on PlatformException {
            final persistedState = await _readAttemptState();
            if (persistedState.lastAttemptId != attemptId ||
                !persistedState.invalidatedAttempts.containsAll(
                  invalidatedAttempts,
                )) {
              rethrow;
            }
          }
          return attemptId;
        } on PlatformException catch (error) {
          try {
            await _restoreUnrecordedInvalidation(inFlightAttemptId);
          } on PlatformException catch (rollbackError) {
            throw AuthException(
              'No se pudo registrar el intento de autenticación ni restaurar '
              'la transacción previa: '
              '${rollbackError.message ?? rollbackError.code}',
            );
          } on MissingPluginException {
            throw const AuthException(
              'No se pudo registrar el intento y el almacenamiento seguro '
              'no está disponible para restaurar la sesión previa.',
            );
          } on FormatException {
            throw const AuthException(
              'No se pudo registrar el intento y el estado de la sesión '
              'previa no es válido.',
            );
          }
          throw AuthException(
            'No se pudo registrar el intento de autenticación: '
            '${error.message ?? error.code}',
          );
        } on MissingPluginException {
          throw const AuthException(
            'El almacenamiento seguro no está disponible en este dispositivo.',
          );
        } on FormatException {
          throw const AuthException(
            'El estado de los intentos de autenticación no es válido.',
          );
        }
      });
    } finally {
      completedRegistration.complete();
    }
  }

  Future<T> _runStorageOperation<T>(Future<T> Function() operation) async {
    final previousOperation = _storageOperationQueue;
    final completedOperation = Completer<void>();
    _storageOperationQueue = completedOperation.future;

    try {
      await previousOperation;
      return await operation();
    } finally {
      completedOperation.complete();
    }
  }

  @override
  Future<AuthTokens?> load() async {
    try {
      final selector = await _activeSelector();
      final key = _keyForSelector(selector);
      final value = await _storage.read(key);
      if (value == null) {
        return null;
      }

      return AuthTokens.fromJson(jsonDecode(value));
    } on PlatformException catch (error) {
      throw AuthException(
        'No se pudieron leer las credenciales guardadas: '
        '${error.message ?? error.code}',
      );
    } on MissingPluginException {
      throw const AuthException(
        'El almacenamiento seguro no está disponible en este dispositivo.',
      );
    } on FormatException {
      throw const AuthException(
        'Las credenciales guardadas no tienen un formato válido.',
      );
    }
  }

  @override
  Future<bool> saveIfCurrent(
    AuthTokens tokens,
    int attemptId,
    bool Function() isCurrent,
  ) {
    return _runStorageOperation(() async {
      if (isCurrent()) {
        _inFlightAttemptId = attemptId;
      }
      try {
        if (!isCurrent()) {
          return false;
        }

        final previousSelector = await _activeSelector();
        final nextSelector = previousSelector == 'a' ? 'b' : 'a';
        await _writeTransaction(
          previousSelector: previousSelector,
          nextSelector: nextSelector,
          attemptId: attemptId,
          committed: false,
        );
        await _storage.write(
          _keyForSelector(nextSelector),
          jsonEncode(tokens.toJson()),
        );
        if (!isCurrent()) {
          return false;
        }

        await _storage.write(_activeKey, nextSelector);
        if (!isCurrent()) {
          return false;
        }

        try {
          await _writeTransaction(
            previousSelector: previousSelector,
            nextSelector: nextSelector,
            attemptId: attemptId,
            committed: true,
          );
        } on PlatformException {
          if (await _activeSelector() == nextSelector) {
            return isCurrent();
          }
          rethrow;
        }
        return isCurrent();
      } on PlatformException catch (error) {
        throw AuthException(
          'No se pudieron guardar las credenciales de forma segura: '
          '${error.message ?? error.code}',
        );
      } on MissingPluginException {
        throw const AuthException(
          'El almacenamiento seguro no está disponible en este dispositivo.',
        );
      } on FormatException {
        throw const AuthException(
          'El estado de las credenciales guardadas no es válido.',
        );
      } finally {
        if (_inFlightAttemptId == attemptId) {
          _inFlightAttemptId = null;
        }
      }
    });
  }

  Future<String?> _activeSelector() async {
    final transactionValue = await _storage.read(_transactionKey);
    if (transactionValue != null) {
      final transaction = jsonDecode(transactionValue);
      final attemptId = transaction is Map<String, dynamic>
          ? transaction['attemptId'] ?? 0
          : null;
      if (transaction is! Map<String, dynamic> ||
          transaction['committed'] is! bool ||
          attemptId is! int ||
          attemptId < 0 ||
          (transaction['previous'] != null &&
              transaction['previous'] != 'a' &&
              transaction['previous'] != 'b') ||
          (transaction['next'] != 'a' && transaction['next'] != 'b')) {
        throw const AuthException(
          'El estado de las credenciales guardadas no es válido.',
        );
      }
      final attemptState = await _readAttemptState();
      final invalidationJournal = await _readInvalidationJournal();
      return transaction['committed'] as bool &&
              !attemptState.invalidatedAttempts.contains(attemptId) &&
              !invalidationJournal.contains(attemptId)
          ? transaction['next'] as String
          : transaction['previous'] as String?;
    }

    final selector = await _storage.read(_activeKey);
    if (selector == null) {
      return null;
    }
    if (selector != 'a' && selector != 'b') {
      throw const AuthException(
        'El estado de las credenciales guardadas no es válido.',
      );
    }
    return selector;
  }

  Future<void> _restoreUnrecordedInvalidation(int? attemptId) async {
    if (attemptId == null) {
      return;
    }

    final attemptState = await _readAttemptState();
    final invalidationJournal = await _readInvalidationJournal();
    if (attemptState.invalidatedAttempts.contains(attemptId) ||
        invalidationJournal.contains(attemptId)) {
      return;
    }

    final transactionValue = await _storage.read(_transactionKey);
    if (transactionValue == null) {
      return;
    }

    final transaction = jsonDecode(transactionValue);
    if (transaction is! Map<String, dynamic> ||
        transaction['committed'] is! bool ||
        transaction['attemptId'] is! int ||
        (transaction['attemptId'] as int) < 0 ||
        (transaction['previous'] != null &&
            transaction['previous'] != 'a' &&
            transaction['previous'] != 'b') ||
        (transaction['next'] != 'a' && transaction['next'] != 'b')) {
      throw const AuthException(
        'El estado de las credenciales guardadas no es válido.',
      );
    }
    if (transaction['attemptId'] != attemptId ||
        transaction['committed'] != true) {
      return;
    }

    await _writeTransaction(
      previousSelector: transaction['previous'] as String?,
      nextSelector: transaction['next'] as String,
      attemptId: attemptId,
      committed: false,
    );
  }

  String _keyForSelector(String? selector) => switch (selector) {
    'a' => _slotAKey,
    'b' => _slotBKey,
    null => _tokensKey,
    _ => throw const AuthException(
      'El estado de las credenciales guardadas no es válido.',
    ),
  };

  Future<void> _writeTransaction({
    required String? previousSelector,
    required String nextSelector,
    required int attemptId,
    required bool committed,
  }) {
    return _storage.write(
      _transactionKey,
      jsonEncode({
        'previous': previousSelector,
        'next': nextSelector,
        'attemptId': attemptId,
        'committed': committed,
      }),
    );
  }

  Future<_AuthAttemptState> _readAttemptState() async {
    final value = await _storage.read(_attemptStateKey);
    if (value == null) {
      return const _AuthAttemptState(lastAttemptId: 0, invalidatedAttempts: {});
    }
    final decoded = jsonDecode(value);
    if (decoded is! Map<String, dynamic>) {
      throw const AuthException(
        'El registro de intentos de autenticación no es válido.',
      );
    }
    final lastAttemptId = decoded['lastAttemptId'];
    final invalidatedAttempts = decoded['invalidatedAttempts'];
    if (lastAttemptId is! int ||
        lastAttemptId < 0 ||
        invalidatedAttempts is! List<Object?> ||
        invalidatedAttempts.any(
          (attemptId) => attemptId is! int || attemptId < 0,
        )) {
      throw const AuthException(
        'El registro de intentos de autenticación no es válido.',
      );
    }
    return _AuthAttemptState(
      lastAttemptId: lastAttemptId,
      invalidatedAttempts: invalidatedAttempts.cast<int>().toSet(),
    );
  }

  Future<void> _writeAttemptState({
    required int lastAttemptId,
    required Set<int> invalidatedAttempts,
  }) {
    final sortedAttempts = invalidatedAttempts.toList()..sort();
    return _storage.write(
      _attemptStateKey,
      jsonEncode({
        'lastAttemptId': lastAttemptId,
        'invalidatedAttempts': sortedAttempts,
      }),
    );
  }

  Future<Set<int>> _readInvalidationJournal() async {
    final value = await _storage.read(_invalidationJournalKey);
    if (value == null) {
      return {};
    }
    final decoded = jsonDecode(value);
    if (decoded is! List<Object?> ||
        decoded.any((attemptId) => attemptId is! int || attemptId < 0)) {
      throw const AuthException(
        'El registro de invalidaciones de autenticación no es válido.',
      );
    }
    return decoded.cast<int>().toSet();
  }

  Future<void> _writeInvalidationJournal(Set<int> attempts) {
    final sortedAttempts = attempts.toList()..sort();
    return _storage.write(_invalidationJournalKey, jsonEncode(sortedAttempts));
  }
}

class _AuthAttemptState {
  const _AuthAttemptState({
    required this.lastAttemptId,
    required this.invalidatedAttempts,
  });

  final int lastAttemptId;
  final Set<int> invalidatedAttempts;
}

class AuthRepository {
  AuthRepository(
    this._client,
    this._tokenStore, {
    Future<void> Function(String tenantId)? prepareTenant,
    Future<bool> Function(String tenantId, Future<bool> Function() persist)?
    commitTenantSession,
  }) : _prepareTenant = prepareTenant ?? _prepareNothing,
       _commitTenantSession = commitTenantSession ?? _commitWithoutActivation;

  final Dio _client;
  final AuthTokenStore _tokenStore;
  final Future<void> Function(String tenantId) _prepareTenant;
  final Future<bool> Function(String tenantId, Future<bool> Function() persist)
  _commitTenantSession;
  int _nextLoginAttempt = 0;
  int _currentLoginAttempt = 0;
  Future<void> _attemptRegistrationQueue = Future<void>.value();
  Future<void> _tokenWriteQueue = Future<void>.value();

  Future<AuthTokens?> login({
    required String email,
    required String password,
  }) async {
    final normalizedEmail = email.trim();
    if (normalizedEmail.isEmpty || password.isEmpty) {
      throw const AuthException('Ingresa tu correo y contraseña.');
    }

    final loginAttempt = ++_nextLoginAttempt;
    _currentLoginAttempt = loginAttempt;
    final tokenAttemptId = await _registerAttempt();
    late final Response<Object?> response;
    try {
      response = await _client.post<Object?>(
        '/auth/login',
        data: {'email': normalizedEmail, 'password': password},
      );
    } on DioException catch (error) {
      throw _loginException(error);
    }

    final responseTokens = AuthTokens.fromJson(response.data);
    final tenantId = await _loadTenantId(responseTokens.accessToken);
    if (loginAttempt != _currentLoginAttempt) {
      return null;
    }
    try {
      await _prepareTenant(tenantId);
    } catch (error) {
      throw AuthException(
        'No se pudo preparar la base local del comercio: $error',
      );
    }
    if (loginAttempt != _currentLoginAttempt) {
      return null;
    }

    final tokens = responseTokens.withTenantId(tenantId);
    final isCurrentAttempt = await _saveTokensIfCurrent(
      loginAttempt,
      tokenAttemptId,
      tokens,
      tenantId,
    );
    if (!isCurrentAttempt || loginAttempt != _currentLoginAttempt) {
      return null;
    }
    return tokens;
  }

  Future<AuthTokens?> loadSavedTokens() => _tokenStore.load();

  Future<AuthSession?> currentSession() async {
    final tokens = await _tokenStore.load();
    if (tokens == null || !tokens.expiresAt.isAfter(DateTime.now().toUtc())) {
      return null;
    }

    final parts = tokens.accessToken.split('.');
    if (parts.length != 3) {
      throw const AuthException(
        'El token de acceso no tiene un formato válido.',
      );
    }

    late final Object? payload;
    try {
      final bytes = base64Url.decode(base64Url.normalize(parts[1]));
      payload = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const AuthException(
        'El token de acceso no tiene un formato válido.',
      );
    }
    if (payload is! Map<String, dynamic>) {
      throw const AuthException(
        'El token de acceso no tiene un formato válido.',
      );
    }

    final userId = _claim(
      payload,
      'sub',
      'nameid',
      'http://schemas.xmlsoap.org/ws/2005/05/identity/claims/nameidentifier',
    );
    final role = _claim(
      payload,
      'role',
      'http://schemas.microsoft.com/ws/2008/06/identity/claims/role',
    );
    if (userId == null || userId.trim().isEmpty) {
      throw const AuthException('El token no identifica al usuario.');
    }

    return AuthSession(
      userId: userId,
      role: switch (role) {
        'Admin' => AuthRole.admin,
        'Cajero' => AuthRole.cashier,
        _ => AuthRole.unknown,
      },
    );
  }

  String? _claim(
    Map<String, dynamic> claims,
    String first, [
    String? second,
    String? third,
  ]) {
    for (final name in [first, second, third]) {
      if (name == null) {
        continue;
      }
      final value = claims[name];
      if (value is String) {
        return value;
      }
    }
    return null;
  }

  Future<String> _loadTenantId(String accessToken) async {
    late final Response<Object?> response;
    try {
      response = await _client.get<Object?>(
        '/auth/session',
        options: Options(headers: {'Authorization': 'Bearer $accessToken'}),
      );
    } on DioException catch (error) {
      if (error.response?.statusCode == 401) {
        throw const AuthException(
          'La sesión no tiene un comercio válido. Inicia sesión nuevamente.',
        );
      }
      throw _loginException(error);
    }

    final data = response.data;
    final tenantId = data is Map<String, dynamic> ? data['tenantId'] : null;
    if (tenantId is! String || !isValidTenantId(tenantId)) {
      throw const AuthException(
        'La API no devolvió un identificador de comercio válido.',
      );
    }
    return tenantId.toLowerCase();
  }

  static Future<void> _prepareNothing(String _) async {}
  static Future<bool> _commitWithoutActivation(
    String _,
    Future<bool> Function() persist,
  ) => persist();

  Future<int> _registerAttempt() async {
    final previousRegistration = _attemptRegistrationQueue;
    final completedRegistration = Completer<void>();
    _attemptRegistrationQueue = completedRegistration.future;

    try {
      await previousRegistration;
      final tokenAttemptId = await _tokenStore.beginAttempt();
      return tokenAttemptId;
    } finally {
      completedRegistration.complete();
    }
  }

  Future<bool> _saveTokensIfCurrent(
    int loginAttempt,
    int tokenAttemptId,
    AuthTokens tokens,
    String tenantId,
  ) async {
    final previousWrite = _tokenWriteQueue;
    final completedWrite = Completer<void>();
    _tokenWriteQueue = completedWrite.future;

    try {
      await previousWrite;
      final pendingRegistration = _attemptRegistrationQueue;
      await pendingRegistration;
      if (loginAttempt != _currentLoginAttempt) {
        return false;
      }

      return await _commitTenantSession(tenantId, () async {
        final saved = await _tokenStore.saveIfCurrent(
          tokens,
          tokenAttemptId,
          () => loginAttempt == _currentLoginAttempt,
        );
        return saved && loginAttempt == _currentLoginAttempt;
      });
    } finally {
      completedWrite.complete();
    }
  }

  AuthException _loginException(DioException error) {
    final responseData = error.response?.data;
    if (responseData is Map<String, dynamic>) {
      final message = responseData['message'];
      if (message is String && message.trim().isNotEmpty) {
        return AuthException(message);
      }
    }

    if (error.response?.statusCode == 401) {
      return const AuthException('Correo o contraseña incorrectos.');
    }
    if (error.response == null) {
      return const AuthException(
        'No se pudo conectar con el servidor. Verifica tu conexión.',
      );
    }
    return const AuthException(
      'No se pudo iniciar sesión. Intenta nuevamente.',
    );
  }
}
