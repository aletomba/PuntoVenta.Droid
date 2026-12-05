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

    final request = adapter.requestOptions!;
    final requestData = request.data;
    final credentials = requestData is String
        ? jsonDecode(requestData)
        : requestData;
    expect(request.method, 'POST');
    expect(request.path, '/auth/login');
    expect(credentials, {'email': 'user@example.test', 'password': 'secret'});
    expect(tokens.accessToken, 'access-token');
    expect(tokens.refreshToken, 'refresh-token');
    expect(tokens.expiresAt.isUtc, isTrue);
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
      await secondLogin;
      expect(tokenStore.savedTokens?.accessToken, 'new-access-token');

      firstResponse.complete(_tokenResponse('old-access-token'));
      await firstLogin;
      expect(tokenStore.savedTokens?.accessToken, 'new-access-token');
    },
  );
}

class _MemoryAuthTokenStore implements AuthTokenStore {
  AuthTokens? savedTokens;

  @override
  Future<void> save(AuthTokens tokens) async {
    savedTokens = tokens;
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
