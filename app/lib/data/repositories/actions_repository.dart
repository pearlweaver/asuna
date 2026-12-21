import 'package:perla/core/api/api_client.dart';
import 'package:perla/core/api/api_exception.dart';
import 'package:perla/core/api/endpoints.dart';
import 'package:perla/data/models/actions.dart';

/// Stateless access to the daemon's quick actions and scoped commands.
///
/// Nothing here is cached: these are side-effecting calls whose answers are
/// shown immediately.
class ActionsRepository {
  ActionsRepository({required this._api});

  final ApiClient _api;

  /// The shell commands the daemon exposes.
  Future<List<ScopedCommand>> scopedCommands() async {
    final body = await _api.getJson(Api.scopedCommands);
    final commands = body['commands'];
    if (commands is! List) return const [];
    return commands
        .whereType<Map<String, dynamic>>()
        .map(ScopedCommand.fromJson)
        .toList();
  }

  /// Runs a built-in quick action, optionally against [target].
  Future<ActionResult> quickAction(String action, {String? target}) async {
    final body = await _api.postJson(
      Api.quickAction,
      body: {'action': action, 'target': ?target},
    );
    return _result(body);
  }

  /// Runs the scoped command [name], optionally against [target].
  Future<ActionResult> scopedCommand(String name, {String? target}) async {
    final body = await _api.postJson(
      Api.scopedCommand,
      body: {'name': name, 'target': ?target},
    );
    return _result(body);
  }

  /// Restarts the companion daemon.
  Future<void> restartService() async {
    await _api.postJson(Api.restartService);
  }

  /// Whether the current bearer token is still accepted.
  ///
  /// A 401 means no; anything else (other errors, unreachable daemon) is
  /// rethrown so the caller can tell "logged out" from "couldn't ask".
  Future<bool> checkSession() async {
    try {
      await _api.getJson(Api.sessionCheck);
      return true;
    } on ApiException catch (e) {
      if (e.isUnauthorized) return false;
      rethrow;
    }
  }

  /// Normalizes the daemon's action answers.
  ///
  /// `/api/quick-action` reports success text as `message` and a screenshot
  /// as `image`, while `/api/scoped-command` uses `output`; all three are
  /// folded into [ActionResult.output] so a screen can show one field.
  ActionResult _result(Map<String, dynamic> body) => ActionResult(
    ok: body['ok'] == true,
    output: (body['output'] ?? body['message'] ?? body['image']) as String?,
    error: body['error'] as String?,
  );
}
