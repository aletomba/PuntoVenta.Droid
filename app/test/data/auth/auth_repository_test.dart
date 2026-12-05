import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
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
    final request = adapter.requestOptions!;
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
}

class _MemoryAuthTokenStore implements AuthTokenStore {
  AuthTokens? savedTokens;

  @override
  Future<bool> saveIfCurrent(
    AuthTokens tokens,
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

  @override
  Future<bool> saveIfCurrent(
    AuthTokens tokens,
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

class _LoginAdapter implements HttpClientAdapter {
  int statusCode = 200;
  Object? responseData;
  RequestOptions? requestOptions;
  Future<ResponseBody> Function(RequestOptions options)? responseHandler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requestOptions = options;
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
