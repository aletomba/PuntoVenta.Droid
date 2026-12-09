import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/providers.dart';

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
  });

  factory AuthTokens.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) {
      throw const AuthException('La respuesta de autenticación no es válida.');
    }

    final accessToken = json['accessToken'];
    final refreshToken = json['refreshToken'];
    final expiresAtValue = json['expiresAt'];
    final expiresAt = expiresAtValue is String
        ? DateTime.tryParse(expiresAtValue)
        : null;
    if (accessToken is! String ||
        accessToken.trim().isEmpty ||
        refreshToken is! String ||
        refreshToken.trim().isEmpty ||
        expiresAt == null) {
      throw const AuthException('La respuesta de autenticación no es válida.');
    }

    return AuthTokens(
      accessToken: accessToken,
      refreshToken: refreshToken,
      expiresAt: expiresAt.toUtc(),
    );
  }

  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;

  Map<String, Object> toJson() => {
    'accessToken': accessToken,
    'refreshToken': refreshToken,
    'expiresAt': expiresAt.toUtc().toIso8601String(),
  };
}

abstract interface class AuthTokenStore {
  Future<AuthTokens?> load();
  Future<bool> saveIfCurrent(AuthTokens tokens, bool Function() isCurrent);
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

  final AuthTokenStorage _storage;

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
    bool Function() isCurrent,
  ) async {
    try {
      if (!isCurrent()) {
        return false;
      }

      final previousSelector = await _activeSelector();
      final nextSelector = previousSelector == 'a' ? 'b' : 'a';
      await _writeTransaction(
        previousSelector: previousSelector,
        nextSelector: nextSelector,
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

      await _writeTransaction(
        previousSelector: previousSelector,
        nextSelector: nextSelector,
        committed: true,
      );
      if (!isCurrent()) {
        await _writeTransaction(
          previousSelector: previousSelector,
          nextSelector: nextSelector,
          committed: false,
        );
        return false;
      }
      return true;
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
    }
  }

  Future<String?> _activeSelector() async {
    final transactionValue = await _storage.read(_transactionKey);
    if (transactionValue != null) {
      final transaction = jsonDecode(transactionValue);
      if (transaction is! Map<String, dynamic> ||
          transaction['committed'] is! bool ||
          (transaction['previous'] != null &&
              transaction['previous'] != 'a' &&
              transaction['previous'] != 'b') ||
          (transaction['next'] != 'a' && transaction['next'] != 'b')) {
        throw const AuthException(
          'El estado de las credenciales guardadas no es válido.',
        );
      }
      return transaction['committed'] as bool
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
    required bool committed,
  }) {
    return _storage.write(
      _transactionKey,
      jsonEncode({
        'previous': previousSelector,
        'next': nextSelector,
        'committed': committed,
      }),
    );
  }
}

class AuthRepository {
  AuthRepository(this._client, this._tokenStore);

  final Dio _client;
  final AuthTokenStore _tokenStore;
  int _loginAttempt = 0;
  Future<void> _tokenWriteQueue = Future<void>.value();

  Future<AuthTokens?> login({
    required String email,
    required String password,
  }) async {
    final normalizedEmail = email.trim();
    if (normalizedEmail.isEmpty || password.isEmpty) {
      throw const AuthException('Ingresa tu correo y contraseña.');
    }

    final loginAttempt = ++_loginAttempt;
    late final Response<Object?> response;
    try {
      response = await _client.post<Object?>(
        '/auth/login',
        data: {'email': normalizedEmail, 'password': password},
      );
    } on DioException catch (error) {
      throw _loginException(error);
    }

    final tokens = AuthTokens.fromJson(response.data);
    final isCurrentAttempt = await _saveTokensIfCurrent(loginAttempt, tokens);
    if (!isCurrentAttempt || loginAttempt != _loginAttempt) {
      return null;
    }
    return tokens;
  }

  Future<bool> _saveTokensIfCurrent(int loginAttempt, AuthTokens tokens) async {
    final previousWrite = _tokenWriteQueue;
    final completedWrite = Completer<void>();
    _tokenWriteQueue = completedWrite.future;

    try {
      await previousWrite;
      if (loginAttempt != _loginAttempt) {
        return false;
      }

      final saved = await _tokenStore.saveIfCurrent(
        tokens,
        () => loginAttempt == _loginAttempt,
      );
      return saved && loginAttempt == _loginAttempt;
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

final authRepositoryProvider = Provider<AuthRepository>((ref) {
  return AuthRepository(
    ref.watch(apiClientProvider),
    SecureAuthTokenStore(
      FlutterSecureAuthTokenStorage(ref.watch(secureStorageProvider)),
    ),
  );
});
