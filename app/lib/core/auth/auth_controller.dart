import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:asuna/core/api/api_client.dart';
import 'package:asuna/core/api/api_exception.dart';
import 'package:asuna/core/api/endpoints.dart';

import 'local_token_source.dart';
import 'token_holder.dart';
import 'token_store.dart';

/// Where the current bearer token came from.
enum AuthSource {
  /// No token: the gate is the only way in.
  none,

  /// The daemon's device-local secret: no gate needed.
  local,

  /// A short-lived token issued by `/api/gate`.
  session,
}

/// Immutable snapshot of the auth state machine.
class AuthState {
  const AuthState({
    this.token,
    this.source = AuthSource.none,
    this.elevated = false,
    this.elevationRemaining,
    this.gateVisible = false,
  });

  /// Bearer token for API calls, when any.
  final String? token;

  /// Where [token] came from.
  final AuthSource source;

  /// Whether full mode (elevated tier) is active.
  final bool elevated;

  /// How long elevation lasts, as reported by the daemon.
  final Duration? elevationRemaining;

  /// Whether the gate screen should be shown.
  final bool gateVisible;

  /// Whether a bearer token is available.
  bool get isAuthed => token != null;
}

/// Owns the auth state machine: bootstrap, gate, elevation and 401 recovery.
///
/// Auth is per call, not a shell guard: a 401 never hides the cached shell,
/// it only surfaces the gate again while online. The controller never talks
/// to dio directly; it goes through [ApiClient] and publishes each state
/// change to [onChanged] and to [holder].
class AuthController {
  AuthController({
    required ApiClient api,
    required TokenStore store,
    required LocalTokenSource localToken,
    required bool Function() isOnline,
    required void Function(AuthState) onChanged,
    AuthTokenHolder? holder,
  }) : this._(api, store, localToken, isOnline, onChanged, holder);

  AuthController._(
    this._api,
    this._store,
    this._localToken,
    this._isOnline,
    this._onChanged,
    AuthTokenHolder? holder,
  ) : _holder = holder ?? AuthTokenHolder();

  final ApiClient _api;
  final TokenStore _store;
  final LocalTokenSource _localToken;
  final bool Function() _isOnline;
  final void Function(AuthState) _onChanged;
  final AuthTokenHolder _holder;

  AuthState _state = const AuthState();

  /// Current snapshot.
  AuthState get state => _state;

  /// Bearer token holder kept in sync with [state], for the API client.
  AuthTokenHolder get holder => _holder;

  /// Restores the best available credential on startup.
  ///
  /// Order: a local token (no gate ever), then a stored session token, then
  /// the gate when online. Offline without a token leaves the cached shell
  /// usable with no gate.
  Future<void> bootstrap() async {
    final local = await _localToken.read();
    if (local != null) {
      _emit(AuthState(token: local, source: AuthSource.local));
      return;
    }
    final stored = await _store.read();
    if (stored != null) {
      _emit(AuthState(token: stored, source: AuthSource.session));
      return;
    }
    _emit(AuthState(gateVisible: _isOnline()));
  }

  /// Exchanges the gate password for a session token and stores it.
  ///
  /// Throws [ApiException] when the daemon rejects the password; the state
  /// is left untouched so the gate stays visible.
  Future<void> gate(String password) async {
    final body = await _api.postJson(Api.gate, body: {'password': password});
    final token = body['token'];
    if (token is! String || token.isEmpty) {
      throw const ApiException(message: 'gate response missing token');
    }
    await _store.write(token);
    _emit(AuthState(token: token, source: AuthSource.session));
  }

  /// Tries to enter full mode with the elevation token.
  ///
  /// Returns whether the daemon accepted it; a rejection leaves the state
  /// unchanged.
  Future<bool> elevate(String elevationToken) async {
    try {
      final body = await _api.postJson(
        Api.elevate,
        body: {'token': elevationToken},
      );
      final expiresIn = body['expires_in'];
      _emit(
        AuthState(
          token: _state.token,
          source: _state.source,
          elevated: true,
          elevationRemaining: expiresIn is num
              ? Duration(seconds: expiresIn.toInt())
              : null,
          gateVisible: _state.gateVisible,
        ),
      );
      return true;
    } on ApiException catch (error) {
      // A 401 is not a wrong elevation token: the session itself is gone, so
      // the gate has to come back instead of the prompt just saying "no".
      if (error.isUnauthorized) handleUnauthorized();
      return false;
    }
  }

  /// Reacts to a 401 from any API call.
  ///
  /// Only a session token is dropped (a local token is never cleared); the
  /// gate comes back only when online, so the cached shell stays usable
  /// offline.
  void handleUnauthorized() {
    final hadSession = _state.source == AuthSource.session;
    if (hadSession) unawaited(_store.clear());
    _emit(
      AuthState(
        token: hadSession ? null : _state.token,
        source: hadSession ? AuthSource.none : _state.source,
        gateVisible: _isOnline(),
      ),
    );
  }

  /// Drops the stored session token and asks for the gate when online.
  Future<void> signOut() async {
    await _store.clear();
    _emit(AuthState(gateVisible: _isOnline()));
  }

  void _emit(AuthState next) {
    _state = next;
    _holder.token = next.token;
    _onChanged(next);
  }
}

/// The latest [AuthState] published by the app's auth controller.
///
/// [AuthController] is a plain object with a change callback, not a
/// [Listenable], so the callback publishes here and widgets watch this.
class AuthStateNotifier extends Notifier<AuthState> {
  @override
  AuthState build() => const AuthState();

  /// Publishes [next], emitted by the auth controller on every change.
  void publish(AuthState next) => state = next;
}

/// The app-wide auth state, for the root and any auth-aware chrome.
final authStateProvider = NotifierProvider<AuthStateNotifier, AuthState>(
  AuthStateNotifier.new,
);

/// The app-wide auth controller.
///
/// Startup builds it from the API client, the token store and connectivity
/// and overrides this provider in the root `ProviderScope`; tests override it
/// with a controller over fakes.
final authControllerProvider = Provider<AuthController>(
  (ref) =>
      throw UnimplementedError('authControllerProvider must be overridden'),
);
