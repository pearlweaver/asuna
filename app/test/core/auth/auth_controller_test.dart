import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/auth/auth_controller.dart';
import 'package:asuna/core/auth/local_token_source.dart';
import 'package:asuna/core/auth/token_holder.dart';
import 'package:asuna/core/auth/token_store.dart';

class _NoLocalToken implements LocalTokenSource {
  @override
  Future<String?> read() async => null;
}

class _FixedLocalToken implements LocalTokenSource {
  _FixedLocalToken(this.token);

  final String? token;

  @override
  Future<String?> read() async => token;
}

void main() {
  late DioAdapter adapter;
  late InMemoryTokenStore store;
  late AuthController auth;
  late bool online;
  late List<AuthState> changes;

  AuthController build({LocalTokenSource? localToken}) => AuthController(
    api: ApiClient(dio: adapter.dio),
    store: store,
    localToken: localToken ?? _NoLocalToken(),
    isOnline: () => online,
    onChanged: changes.add,
  );

  setUp(() {
    final dio = Dio(BaseOptions(baseUrl: 'http://x'));
    adapter = DioAdapter(dio: dio);
    store = InMemoryTokenStore();
    online = true;
    changes = <AuthState>[];
    auth = build();
  });

  test('gate stores the session token', () async {
    adapter.onPost(
      '/api/gate',
      data: {'password': 'pw'},
      (s) => s.reply(200, {'token': 't1', 'expires_in': 86400}),
    );
    await auth.gate('pw');
    expect(await store.read(), 't1');
    expect(auth.state.gateVisible, isFalse);
    expect(auth.state.source, AuthSource.session);
  });

  test('a 401 while offline keeps the cached shell usable', () async {
    await store.write('t1');
    online = false;
    auth.handleUnauthorized();
    expect(auth.state.gateVisible, isFalse);
  });

  test('a 401 while online asks for the gate again', () async {
    await store.write('t1');
    auth.handleUnauthorized();
    expect(auth.state.gateVisible, isTrue);
  });

  test('elevate flips full mode', () async {
    await store.write('t1');
    adapter.onPost(
      '/api/elevate',
      data: {'token': 'elev'},
      (s) => s.reply(200, {'tier': 2, 'expires_in': 900}),
    );
    expect(await auth.elevate('elev'), isTrue);
    expect(auth.state.elevated, isTrue);
    expect(auth.state.elevationRemaining, const Duration(seconds: 900));
  });

  test('bootstrap prefers the local token and never gates', () async {
    auth = build(localToken: _FixedLocalToken('loc'));
    await store.write('sess');
    await auth.bootstrap();
    expect(auth.state.token, 'loc');
    expect(auth.state.source, AuthSource.local);
    expect(auth.state.gateVisible, isFalse);
  });

  test('bootstrap falls back to the stored session token', () async {
    await store.write('sess');
    await auth.bootstrap();
    expect(auth.state.token, 'sess');
    expect(auth.state.source, AuthSource.session);
    expect(auth.state.gateVisible, isFalse);
  });

  test('bootstrap shows the gate when online without a token', () async {
    await auth.bootstrap();
    expect(auth.state.isAuthed, isFalse);
    expect(auth.state.gateVisible, isTrue);
  });

  test('bootstrap hides the gate when offline without a token', () async {
    online = false;
    await auth.bootstrap();
    expect(auth.state.isAuthed, isFalse);
    expect(auth.state.gateVisible, isFalse);
  });

  test('a 401 clears a session token from the store', () async {
    await store.write('sess');
    await auth.bootstrap();
    auth.handleUnauthorized();
    expect(await store.read(), isNull);
    expect(auth.state.token, isNull);
    expect(auth.state.source, AuthSource.none);
  });

  test('a 401 never clears a local token', () async {
    auth = build(localToken: _FixedLocalToken('loc'));
    await auth.bootstrap();
    auth.handleUnauthorized();
    expect(auth.state.token, 'loc');
    expect(auth.state.source, AuthSource.local);
  });

  test('signOut clears the store and shows the gate when online', () async {
    await store.write('sess');
    await auth.bootstrap();
    await auth.signOut();
    expect(await store.read(), isNull);
    expect(auth.state.isAuthed, isFalse);
    expect(auth.state.gateVisible, isTrue);
  });

  test('signOut keeps the gate hidden when offline', () async {
    await store.write('sess');
    await auth.bootstrap();
    online = false;
    await auth.signOut();
    expect(await store.read(), isNull);
    expect(auth.state.gateVisible, isFalse);
  });

  test('every state change is reported and mirrored into the holder', () async {
    await store.write('sess');
    await auth.bootstrap();
    expect(changes.last.token, 'sess');
    expect(auth.holder.token, 'sess');

    auth.handleUnauthorized();
    expect(changes.last.token, isNull);
    expect(auth.holder.token, isNull);
  });

  test('a shared holder receives the token', () async {
    final holder = AuthTokenHolder();
    auth = AuthController(
      api: ApiClient(dio: adapter.dio, tokenProvider: () async => holder.token),
      store: store,
      localToken: _NoLocalToken(),
      isOnline: () => online,
      onChanged: changes.add,
      holder: holder,
    );
    adapter.onPost(
      '/api/gate',
      data: {'password': 'pw'},
      (s) => s.reply(200, {'token': 't1', 'expires_in': 86400}),
    );
    await auth.gate('pw');
    expect(holder.token, 't1');
    expect(auth.holder, same(holder));
  });

  test('a failed gate keeps the gate visible and stores nothing', () async {
    adapter.onPost(
      '/api/gate',
      data: {'password': 'bad'},
      (s) => s.reply(401, {'error': 'invalid password'}),
    );
    await expectLater(auth.gate('bad'), throwsA(isA<ApiException>()));
    expect(await store.read(), isNull);
    expect(auth.state.isAuthed, isFalse);
  });

  test('a failed elevate leaves full mode off', () async {
    adapter.onPost(
      '/api/elevate',
      data: {'token': 'bad'},
      (s) => s.reply(403, {'error': 'invalid elevation token'}),
    );
    expect(await auth.elevate('bad'), isFalse);
    expect(auth.state.elevated, isFalse);
  });

  test('a 401 while elevating re-locks the session instead of just failing',
      () async {
    await store.write('t1');
    await auth.bootstrap();
    adapter.onPost(
      '/api/elevate',
      data: {'token': 'elev'},
      (s) => s.reply(401, {'error': 'unauthorized'}),
    );

    expect(await auth.elevate('elev'), isFalse);
    expect(await store.read(), isNull);
    expect(auth.state.gateVisible, isTrue);
  });
}
