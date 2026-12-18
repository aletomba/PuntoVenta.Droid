import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:punto_venta/data/auth/auth_repository.dart';

void main() {
  late Dio client;
  late _LoginAdapter adapter;
  late _MemoryAuthTokenStore tokenStore;
  late AuthRepository repository;

  setUp(() {
    adapter = _LoginAdapter();
    client = Dio(BaseOptions(baseUrl: 'https://api.example.test'))
      ..httpClientAdapter = adapter;
    tokenStore = _MemoryAuthTokenStore();
    repository = AuthRepository(client, tokenStore);
  });

  tearDown(() {
    client.close(force: true);
  });

  test('sends credentials to the API and saves the returned tokens', () async {
    adapter.responseData = {
      'accessToken': 'access-token',
      'refreshToken': 'refresh-token',
      'expiresAt': '2026-11-23T20:30:00Z',
    };

    final tokens = await repository.login(
      email: '  user@example.test ',
      password: 'secret',
    );

    expect(tokens, isNotNull);
    final request = adapter.requests.first;
    final sessionRequest = adapter.requests.last;
    final requestData = request.data;
    final credentials = requestData is String
        ? jsonDecode(requestData)
        : requestData;
    expect(request.method, 'POST');
    expect(request.path, '/auth/login');
    expect(credentials, {'email': 'user@example.test', 'password': 'secret'});
    expect(tokens?.accessToken, 'access-token');
    expect(tokens?.refreshToken, 'refresh-token');
    expect(tokens?.expiresAt.isUtc, isTrue);
    expect(tokens?.tenantId, _tenantId);
    expect(sessionRequest.method, 'GET');
    expect(sessionRequest.path, '/auth/session');
    expect(sessionRequest.headers['Authorization'], 'Bearer access-token');
    expect(tokenStore.savedTokens, tokens);
  });

  test('surfaces API login errors without storing tokens', () async {
    adapter.statusCode = 401;
    adapter.responseData = {
      'code': 'invalid_credentials',
      'message': 'Correo o contraseña incorrectos.',
    };

    await expectLater(
      repository.login(email: 'user@example.test', password: 'wrong'),
      throwsA(
        isA<AuthException>().having(
          (error) => error.message,
          'message',
          'Correo o contraseña incorrectos.',
        ),
      ),
    );
    expect(tokenStore.savedTokens, isNull);
  });

  test('rejects malformed token responses without storing them', () async {
    adapter.responseData = {
      'accessToken': 'access-token',
      'expiresAt': '2026-11-23T20:30:00Z',
    };

    await expectLater(
      repository.login(email: 'user@example.test', password: 'secret'),
      throwsA(isA<AuthException>()),
    );
    expect(tokenStore.savedTokens, isNull);
  });

  test('rejects a session without a valid tenant identity', () async {
    adapter.responseData = {
      'accessToken': 'access-token',
      'refreshToken': 'refresh-token',
      'expiresAt': '2026-11-23T20:30:00Z',
    };
    adapter.sessionResponseData = {'tenantId': 'not-a-guid'};

    await expectLater(
      repository.login(email: 'user@example.test', password: 'secret'),
      throwsA(isA<AuthException>()),
    );

    expect(tokenStore.savedTokens, isNull);
  });

  test(
    'does not save tokens if the tenant database cannot be prepared',
    () async {
      repository = AuthRepository(
        client,
        tokenStore,
        prepareTenant: (_) async => throw StateError('database unavailable'),
      );
      adapter.responseData = {
        'accessToken': 'access-token',
        'refreshToken': 'refresh-token',
        'expiresAt': '2026-11-23T20:30:00Z',
      };

      await expectLater(
        repository.login(email: 'user@example.test', password: 'secret'),
        throwsA(isA<AuthException>()),
      );

      expect(tokenStore.savedTokens, isNull);
    },
  );

  test(
    'does not overwrite a newer session when login responses arrive out of order',
    () async {
      final firstResponse = Completer<ResponseBody>();
      final secondResponse = Completer<ResponseBody>();
      final firstRequestStarted = Completer<void>();
      final secondRequestStarted = Completer<void>();
      var requestCount = 0;
      adapter.responseHandler = (_) {
        requestCount++;
        if (requestCount == 1) {
          firstRequestStarted.complete();
          return firstResponse.future;
        }

        secondRequestStarted.complete();
        return secondResponse.future;
      };

      final firstLogin = repository.login(
        email: 'first@example.test',
        password: 'secret',
      );
      await firstRequestStarted.future;

      final secondLogin = repository.login(
        email: 'second@example.test',
        password: 'secret',
      );
      await secondRequestStarted.future;

      secondResponse.complete(_tokenResponse('new-access-token'));
      final secondTokens = await secondLogin;
      expect(secondTokens?.accessToken, 'new-access-token');
      expect(tokenStore.savedTokens?.accessToken, 'new-access-token');

      firstResponse.complete(_tokenResponse('old-access-token'));
      final firstTokens = await firstLogin;
      expect(firstTokens, isNull);
      expect(tokenStore.savedTokens?.accessToken, 'new-access-token');
    },
  );

  test(
    'serializes token writes when a newer login finishes during an older write',
    () async {
      final store = _ControlledAuthTokenStore();
      repository = AuthRepository(client, store);
      final firstResponse = Completer<ResponseBody>();
      final secondResponse = Completer<ResponseBody>();
      final firstRequestStarted = Completer<void>();
      final secondRequestStarted = Completer<void>();
      var requestCount = 0;
      adapter.responseHandler = (_) {
        requestCount++;
        if (requestCount == 1) {
          firstRequestStarted.complete();
          return firstResponse.future;
        }

        secondRequestStarted.complete();
        return secondResponse.future;
      };

      final firstLogin = repository.login(
        email: 'first@example.test',
        password: 'secret',
      );
      await firstRequestStarted.future;
      firstResponse.complete(_tokenResponse('old-access-token'));
      await store.firstSaveStarted.future;

      final secondLogin = repository.login(
        email: 'second@example.test',
        password: 'secret',
      );
      await secondRequestStarted.future;
      secondResponse.complete(_tokenResponse('new-access-token'));
      await Future<void>.delayed(Duration.zero);
      expect(store.pendingWrites, hasLength(1));

      store.pendingWrites[0].complete();
      expect(await firstLogin, isNull);
      await store.secondSaveStarted.future;
      store.pendingWrites[1].complete();

      final secondTokens = await secondLogin;
      expect(secondTokens?.accessToken, 'new-access-token');
      expect(store.savedTokens?.accessToken, 'new-access-token');
    },
  );

  test(
    'continues with the newer login when an older token write fails',
    () async {
      final store = _ControlledAuthTokenStore();
      repository = AuthRepository(client, store);
      final firstResponse = Completer<ResponseBody>();
      final secondResponse = Completer<ResponseBody>();
      final firstRequestStarted = Completer<void>();
      final secondRequestStarted = Completer<void>();
      var requestCount = 0;
      adapter.responseHandler = (_) {
        requestCount++;
        if (requestCount == 1) {
          firstRequestStarted.complete();
          return firstResponse.future;
        }

        secondRequestStarted.complete();
        return secondResponse.future;
      };

      final firstLogin = repository.login(
        email: 'first@example.test',
        password: 'secret',
      );
      await firstRequestStarted.future;
      firstResponse.complete(_tokenResponse('old-access-token'));
      await store.firstSaveStarted.future;

      final secondLogin = repository.login(
        email: 'second@example.test',
        password: 'secret',
      );
      await secondRequestStarted.future;
      secondResponse.complete(_tokenResponse('new-access-token'));
      await Future<void>.delayed(Duration.zero);
      expect(store.pendingWrites, hasLength(1));

      store.pendingWrites[0].completeError(
        const AuthException('No se pudieron guardar las credenciales.'),
      );
      await expectLater(firstLogin, throwsA(isA<AuthException>()));
      await store.secondSaveStarted.future;
      store.pendingWrites[1].complete();

      final secondTokens = await secondLogin;
      expect(secondTokens?.accessToken, 'new-access-token');
      expect(store.savedTokens?.accessToken, 'new-access-token');
    },
  );

  test(
    'does not persist an in-flight write after a newer login fails',
    () async {
      final store = _ControlledAuthTokenStore();
      final existingTokens = AuthTokens(
        accessToken: 'existing-access-token',
        refreshToken: 'existing-refresh-token',
        expiresAt: DateTime.utc(2026, 11, 23, 20, 30),
      );
      store.savedTokens = existingTokens;
      repository = AuthRepository(client, store);
      final firstResponse = Completer<ResponseBody>();
      final secondResponse = Completer<ResponseBody>();
      final firstRequestStarted = Completer<void>();
      final secondRequestStarted = Completer<void>();
      var requestCount = 0;
      adapter.responseHandler = (_) {
        requestCount++;
        if (requestCount == 1) {
          firstRequestStarted.complete();
          return firstResponse.future;
        }

        secondRequestStarted.complete();
        return secondResponse.future;
      };

      final firstLogin = repository.login(
        email: 'first@example.test',
        password: 'secret',
      );
      await firstRequestStarted.future;
      firstResponse.complete(_tokenResponse('old-access-token'));
      await store.firstSaveStarted.future;

      final secondLogin = repository.login(
        email: 'second@example.test',
        password: 'wrong',
      );
      await secondRequestStarted.future;
      secondResponse.complete(_errorResponse(401));
      await expectLater(secondLogin, throwsA(isA<AuthException>()));

      expect(store.pendingWrites, hasLength(1));
      store.pendingWrites[0].complete();

      expect(await firstLogin, isNull);
      expect(store.savedTokens, existingTokens);
    },
  );

  test(
    'keeps the previous tokens when a newer login supersedes a staged write',
    () async {
      final storage = _MemoryAuthTokenStorage();
      storage.values['auth.tokens'] = jsonEncode(
        _tokens('existing-token').toJson(),
      );
      final writeStarted = Completer<void>();
      final finishWrite = Completer<void>();
      storage.beforeWrite = (key, _) async {
        if (key == 'auth.tokens.a') {
          writeStarted.complete();
          await finishWrite.future;
        }
      };
      final store = SecureAuthTokenStore(storage);
      var isCurrent = true;

      final attemptId = await store.beginAttempt();
      final save = store.saveIfCurrent(
        _tokens('stale-token'),
        attemptId,
        () => isCurrent,
      );
      await writeStarted.future;
      isCurrent = false;
      finishWrite.complete();

      expect(await save, isFalse);
      final loaded = await SecureAuthTokenStore(storage).load();
      expect(loaded?.accessToken, 'existing-token');
    },
  );

  test(
    'loads the previous tokens if committing a staged write fails',
    () async {
      final storage = _MemoryAuthTokenStorage();
      storage.values['auth.tokens'] = jsonEncode(
        _tokens('existing-token').toJson(),
      );
      storage.beforeWrite = (key, value) async {
        if (key == 'auth.tokens.transaction' &&
            (jsonDecode(value) as Map<String, dynamic>)['committed'] == true) {
          throw PlatformException(code: 'write_failed');
        }
      };
      final store = SecureAuthTokenStore(storage);
      final attemptId = await store.beginAttempt();

      await expectLater(
        store.saveIfCurrent(_tokens('new-token'), attemptId, () => true),
        throwsA(isA<AuthException>()),
      );

      final loaded = await SecureAuthTokenStore(storage).load();
      expect(loaded?.accessToken, 'existing-token');
    },
  );

  test(
    'confirms saved tokens if the commit marker write fails after persisting',
    () async {
      final storage = _MemoryAuthTokenStorage();
      storage.values['auth.tokens'] = jsonEncode(
        _tokens('existing-token').toJson(),
      );
      final store = SecureAuthTokenStore(storage);
      final attemptId = await store.beginAttempt();
      storage.afterWrite = (key, value) async {
        if (key == 'auth.tokens.transaction' &&
            (jsonDecode(value) as Map<String, dynamic>)['committed'] == true) {
          throw PlatformException(code: 'write_failed_after_persist');
        }
      };

      final saved = await store.saveIfCurrent(
        _tokens('new-token'),
        attemptId,
        () => true,
      );

      expect(saved, isTrue);
      final loaded = await SecureAuthTokenStore(storage).load();
      expect(loaded?.accessToken, 'new-token');
    },
  );

  test(
    'keeps previous tokens when a newer login fails during transaction commit',
    () async {
      final storage = _MemoryAuthTokenStorage();
      storage.values['auth.tokens'] = jsonEncode(
        _tokens('existing-token').toJson(),
      );
      final commitStarted = Completer<void>();
      final finishCommit = Completer<void>();
      final firstResponse = Completer<ResponseBody>();
      final secondResponse = Completer<ResponseBody>();
      final firstRequestStarted = Completer<void>();
      final secondRequestStarted = Completer<void>();
      var requestCount = 0;
      storage.beforeWrite = (key, value) async {
        if (key == 'auth.tokens.transaction' &&
            (jsonDecode(value) as Map<String, dynamic>)['committed'] == true) {
          commitStarted.complete();
          await finishCommit.future;
        }
      };
      final store = SecureAuthTokenStore(storage);
      repository = AuthRepository(client, store);
      adapter.responseHandler = (_) {
        requestCount++;
        if (requestCount == 1) {
          firstRequestStarted.complete();
          return firstResponse.future;
        }

        secondRequestStarted.complete();
        return secondResponse.future;
      };

      final firstLogin = repository.login(
        email: 'first@example.test',
        password: 'secret',
      );
      await firstRequestStarted.future;
      firstResponse.complete(_tokenResponse('stale-token'));
      await commitStarted.future;

      final secondLogin = repository.login(
        email: 'second@example.test',
        password: 'wrong',
      );
      await Future<void>.delayed(Duration.zero);
      expect(secondRequestStarted.isCompleted, isFalse);
      finishCommit.complete();
      await secondRequestStarted.future;
      secondResponse.complete(_errorResponse(401));
      await expectLater(secondLogin, throwsA(isA<AuthException>()));

      expect(await firstLogin, isNull);
      final transaction =
          jsonDecode(storage.values['auth.tokens.transaction']!)
              as Map<String, dynamic>;
      expect(transaction['committed'], isTrue);

      final loaded = await SecureAuthTokenStore(storage).load();
      expect(loaded?.accessToken, 'existing-token');
    },
  );

  test(
    'recovers previous tokens if invalidation registration is interrupted',
    () async {
      final storage = _MemoryAuthTokenStorage();
      storage.values['auth.tokens'] = jsonEncode(
        _tokens('existing-token').toJson(),
      );
      final store = SecureAuthTokenStore(storage);
      final firstAttemptId = await store.beginAttempt();
      final commitStarted = Completer<void>();
      final finishCommit = Completer<void>();
      var isFirstAttemptCurrent = true;
      storage.beforeWrite = (key, value) async {
        if (key == 'auth.tokens.transaction' &&
            (jsonDecode(value) as Map<String, dynamic>)['committed'] == true) {
          commitStarted.complete();
          await finishCommit.future;
        }
      };

      final firstSave = store.saveIfCurrent(
        _tokens('stale-token'),
        firstAttemptId,
        () => isFirstAttemptCurrent,
      );
      await commitStarted.future;

      storage.afterWrite = (key, _) async {
        if (key == 'auth.tokens.attempt_state') {
          throw PlatformException(code: 'interrupted_after_write');
        }
      };
      final nextAttempt = store.beginAttempt();
      isFirstAttemptCurrent = false;
      finishCommit.complete();
      expect(await nextAttempt, 2);

      expect(await firstSave, isFalse);
      final attemptState =
          jsonDecode(storage.values['auth.tokens.attempt_state']!)
              as Map<String, dynamic>;
      expect(attemptState['invalidatedAttempts'], [firstAttemptId]);
      final transaction =
          jsonDecode(storage.values['auth.tokens.transaction']!)
              as Map<String, dynamic>;
      expect(transaction['committed'], isTrue);

      final loaded = await SecureAuthTokenStore(storage).load();
      expect(loaded?.accessToken, 'existing-token');
    },
  );

  test(
    'falls back to attempt state when invalidation journal write fails',
    () async {
      final storage = _MemoryAuthTokenStorage();
      storage.values['auth.tokens'] = jsonEncode(
        _tokens('existing-token').toJson(),
      );
      final store = SecureAuthTokenStore(storage);
      final firstAttemptId = await store.beginAttempt();
      final commitStarted = Completer<void>();
      final finishCommit = Completer<void>();
      var isFirstAttemptCurrent = true;
      storage.beforeWrite = (key, value) async {
        if (key == 'auth.tokens.transaction' &&
            (jsonDecode(value) as Map<String, dynamic>)['committed'] == true) {
          commitStarted.complete();
          await finishCommit.future;
        }
        if (key == 'auth.tokens.invalidation_journal') {
          throw PlatformException(code: 'invalidation_write_failed');
        }
      };

      final firstSave = store.saveIfCurrent(
        _tokens('stale-token'),
        firstAttemptId,
        () => isFirstAttemptCurrent,
      );
      await commitStarted.future;

      final nextAttempt = store.beginAttempt();
      isFirstAttemptCurrent = false;
      finishCommit.complete();
      expect(await nextAttempt, 2);

      expect(await firstSave, isFalse);
      final attemptState =
          jsonDecode(storage.values['auth.tokens.attempt_state']!)
              as Map<String, dynamic>;
      expect(attemptState['invalidatedAttempts'], [firstAttemptId]);

      final loaded = await SecureAuthTokenStore(storage).load();
      expect(loaded?.accessToken, 'existing-token');
    },
  );

  test(
    'does not restore a prior login when both invalidation writes fail',
    () async {
      final storage = _MemoryAuthTokenStorage();
      storage.values['auth.tokens'] = jsonEncode(
        _tokens('existing-token').toJson(),
      );
      final commitStarted = Completer<void>();
      final finishCommit = Completer<void>();
      final firstResponse = Completer<ResponseBody>();
      final firstRequestStarted = Completer<void>();
      var requestCount = 0;
      storage.beforeWrite = (key, value) async {
        if (key == 'auth.tokens.transaction' &&
            (jsonDecode(value) as Map<String, dynamic>)['committed'] == true) {
          commitStarted.complete();
          await finishCommit.future;
        }
        if (key == 'auth.tokens.attempt_state' &&
            (jsonDecode(value) as Map<String, dynamic>)['lastAttemptId'] == 2) {
          throw PlatformException(code: 'attempt_state_write_failed');
        }
        if (key == 'auth.tokens.invalidation_journal') {
          throw PlatformException(code: 'invalidation_write_failed');
        }
      };
      final store = SecureAuthTokenStore(storage);
      repository = AuthRepository(client, store);
      adapter.responseHandler = (_) {
        requestCount++;
        if (requestCount == 1) {
          firstRequestStarted.complete();
          return firstResponse.future;
        }
        throw StateError('The unregistered login must not reach the API.');
      };

      final firstLogin = repository.login(
        email: 'first@example.test',
        password: 'secret',
      );
      await firstRequestStarted.future;
      firstResponse.complete(_tokenResponse('stale-token'));
      await commitStarted.future;

      final secondLogin = repository.login(
        email: 'second@example.test',
        password: 'wrong',
      );
      await Future<void>.delayed(Duration.zero);
      expect(requestCount, 1);
      finishCommit.complete();

      await expectLater(secondLogin, throwsA(isA<AuthException>()));
      expect(await firstLogin, isNull);
      final transaction =
          jsonDecode(storage.values['auth.tokens.transaction']!)
              as Map<String, dynamic>;
      expect(transaction['committed'], isFalse);
      final loaded = await SecureAuthTokenStore(storage).load();
      expect(loaded?.accessToken, 'existing-token');
    },
  );

  test('loads committed tokens from the secure token store', () async {
    final storage = _MemoryAuthTokenStorage();
    final store = SecureAuthTokenStore(storage);
    final attemptId = await store.beginAttempt();

    expect(
      await store.saveIfCurrent(_tokens('new-token'), attemptId, () => true),
      isTrue,
    );
    final loaded = await SecureAuthTokenStore(storage).load();

    expect(loaded?.accessToken, 'new-token');
  });

  test(
    'reads the Admin role and user id from the stored access token',
    () async {
      tokenStore.savedTokens = AuthTokens(
        accessToken: _tokenWithClaims({'sub': 'admin-user', 'role': 'Admin'}),
        refreshToken: 'refresh-token',
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 5)),
      );

      final session = await repository.currentSession();

      expect(session?.userId, 'admin-user');
      expect(session?.role, AuthRole.admin);
    },
  );

  test('does not expose a session after the access token expires', () async {
    tokenStore.savedTokens = AuthTokens(
      accessToken: _tokenWithClaims({'sub': 'admin-user', 'role': 'Admin'}),
      refreshToken: 'refresh-token',
      expiresAt: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
    );

    expect(await repository.currentSession(), isNull);
  });
}

String _tokenWithClaims(Map<String, Object> claims) {
  final payload = base64Url.encode(utf8.encode(jsonEncode(claims)));
  return 'header.$payload.signature';
}

class _MemoryAuthTokenStore implements AuthTokenStore {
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

class _ControlledAuthTokenStore implements AuthTokenStore {
  final firstSaveStarted = Completer<void>();
  final secondSaveStarted = Completer<void>();
  final pendingWrites = <Completer<void>>[];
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

    final write = Completer<void>();
    final writeIndex = pendingWrites.length;
    pendingWrites.add(write);

    if (writeIndex == 0) {
      firstSaveStarted.complete();
    } else if (writeIndex == 1) {
      secondSaveStarted.complete();
    }

    final previousTokens = savedTokens;
    await write.future;
    savedTokens = tokens;
    if (!isCurrent()) {
      savedTokens = previousTokens;
      return false;
    }
    return true;
  }
}

class _MemoryAuthTokenStorage implements AuthTokenStorage {
  final values = <String, String>{};
  Future<void> Function(String key, String value)? beforeWrite;
  Future<void> Function(String key, String value)? afterWrite;

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    await beforeWrite?.call(key, value);
    values[key] = value;
    await afterWrite?.call(key, value);
  }
}

class _LoginAdapter implements HttpClientAdapter {
  int statusCode = 200;
  Object? responseData;
  Object? sessionResponseData = {'tenantId': _tenantId};
  int sessionStatusCode = 200;
  RequestOptions? requestOptions;
  final requests = <RequestOptions>[];
  Future<ResponseBody> Function(RequestOptions options)? responseHandler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requestOptions = options;
    requests.add(options);
    if (options.path == '/auth/session') {
      return ResponseBody.fromString(
        jsonEncode(sessionResponseData),
        sessionStatusCode,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }

    final handler = responseHandler;
    if (handler != null) {
      return handler(options);
    }

    return ResponseBody.fromString(
      jsonEncode(responseData),
      statusCode,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

const _tenantId = 'c3e6620a-7fd0-43eb-9fc9-a6de068304d9';

AuthTokens _tokens(String accessToken) => AuthTokens(
  accessToken: accessToken,
  refreshToken: '$accessToken-refresh',
  expiresAt: DateTime.utc(2026, 11, 23, 20, 30),
);

ResponseBody _tokenResponse(String accessToken) {
  return ResponseBody.fromString(
    jsonEncode({
      'accessToken': accessToken,
      'refreshToken': '$accessToken-refresh',
      'expiresAt': '2026-11-23T20:30:00Z',
    }),
    200,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

ResponseBody _errorResponse(int statusCode) {
  return ResponseBody.fromString(
    jsonEncode({'message': 'Correo o contraseña incorrectos.'}),
    statusCode,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}
