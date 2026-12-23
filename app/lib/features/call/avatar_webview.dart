import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:webview_flutter/webview_flutter.dart';
// Android-only media settings live on the Android implementation; it is the
// same pinned version webview_flutter resolves.
import 'package:webview_flutter_android/webview_flutter_android.dart';

/// The avatar page as a call sees it: commands out, page events in.
///
/// The call controller talks to this interface, never to a WebView, so the
/// state machine is testable without a platform view. On Android it is backed
/// by [WebViewAvatar]; where no WebView exists (Linux) the call runs with
/// [UnsupportedCallAvatar] and every reply clip plays through the app's own
/// clip player.
abstract class CallAvatar {
  /// Events pushed by the page (`ready`, `model-loaded`, `model-error`,
  /// `page-error`, `playback-ended`, `playback-error`), already decoded.
  Stream<Map<String, dynamic>> get messages;

  /// Hands the page its bearer token (it fetches the VRM and audio itself).
  void setToken(String token);

  /// Tells the page which expression state to show:
  /// `listening`, `thinking`, `speaking` or `idle`.
  void setState(String state);

  /// Plays a daemon voice clip ([clipPath]) and reports back with [id].
  void play(String clipPath, String id);

  /// Stops playback and the mouth immediately.
  void stop();

  /// Plays a named emote (a gesture) on the avatar; unknown names are a
  /// no-op on the page.
  void emote(String name);
}

/// A [CallAvatar] for platforms without a WebView: commands are dropped and
/// the page never reports anything, so the call falls back to the app's clip
/// player.
class UnsupportedCallAvatar implements CallAvatar {
  const UnsupportedCallAvatar();

  @override
  Stream<Map<String, dynamic>> get messages => const Stream.empty();

  @override
  void setToken(String token) {}

  @override
  void setState(String state) {}

  @override
  void play(String clipPath, String id) {}

  @override
  void stop() {}

  @override
  void emote(String name) {}
}

/// The pure wire protocol between the call and the avatar page.
///
/// Host -> page is JavaScript against the page's `AsunaAvatar` API; page ->
/// host is JSON strings on the `AsunaHost` channel. Both directions are plain
/// string handling, so they are tested without a WebView.
abstract final class AvatarBridge {
  /// The page's public JavaScript object.
  static const String api = 'AsunaAvatar';

  /// The JavaScript channel the page posts its events to.
  static const String channel = 'AsunaHost';

  static String setToken(String token) => '$api.setToken(${jsonEncode(token)})';

  static String setState(String state) => '$api.setState(${jsonEncode(state)})';

  static String play(String clipPath, String id) =>
      '$api.play(${jsonEncode(clipPath)}, ${jsonEncode(id)})';

  static String stop() => '$api.stop()';

  static String emote(String name) => '$api.emote(${jsonEncode(name)})';

  /// Decodes one raw channel message, or null when it is not a JSON object.
  static Map<String, dynamic>? parseMessage(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } on FormatException {
      return null;
    }
  }
}

/// [CallAvatar] backed by the Android WebView.
///
/// The [WebViewController] is attached by [AvatarWebView] once the widget has
/// built; commands sent before that are dropped (the call only sends after the
/// page reported `ready`, which implies an attached controller). [runJavaScript]
/// is a test seam that replaces the real controller.
///
/// Token delivery is idempotent and page-scoped: [setToken] remembers the
/// token, [pageFinished] retries it once the page script exists, and
/// [pageStarted] forgets the delivered one so a reload gets it again.
class WebViewAvatar implements CallAvatar {
  WebViewAvatar({this._runJavaScript});

  /// Whether this platform can host the avatar page in a WebView.
  ///
  /// Call mode is Android-only: the Linux build has no WebView and keeps its
  /// existing behaviour untouched.
  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  final Future<void> Function(String script)? _runJavaScript;
  final StreamController<Map<String, dynamic>> _messages =
      StreamController<Map<String, dynamic>>.broadcast();

  WebViewController? _controller;

  /// The last token handed over, and the last one actually sent to this page.
  String? _token;
  String? _deliveredToken;

  @override
  Stream<Map<String, dynamic>> get messages => _messages.stream;

  /// Binds the platform controller created by [AvatarWebView].
  void attach(WebViewController controller) => _controller = controller;

  /// Whether a controller is attached (or a test runner was injected).
  bool get isAttached => _controller != null || _runJavaScript != null;

  /// Called when a new page starts loading: the next page needs the token
  /// again.
  void pageStarted() => _deliveredToken = null;

  /// Called when the page finished loading: the page's script exists now, so
  /// a token that was set earlier can finally be delivered.
  void pageFinished() => _flushToken();

  /// Decodes one `AsunaHost` channel message onto [messages].
  void handlePlatformMessage(JavaScriptMessage message) {
    final parsed = AvatarBridge.parseMessage(message.message);
    if (parsed != null) _messages.add(parsed);
  }

  /// Reports a page that could not load, so the call falls back to the app's
  /// clip player.
  void handlePageError(String error) {
    _messages.add({'type': 'page-error', 'error': error});
  }

  void _send(String script) {
    final run = _runJavaScript;
    if (run != null) {
      unawaited(run(script));
      return;
    }
    final controller = _controller;
    if (controller == null) return;
    unawaited(
      controller.runJavaScript(script).catchError((Object error) {
        debugPrint('[call/avatar] JavaScript failed: $error');
      }),
    );
  }

  /// Sends the token at most once per page, and only when a page is there to
  /// receive it.
  void _flushToken() {
    final token = _token;
    if (token == null || token.isEmpty) return;
    if (token == _deliveredToken || !isAttached) return;
    _deliveredToken = token;
    _send(AvatarBridge.setToken(token));
  }

  @override
  void setToken(String token) {
    _token = token;
    _flushToken();
  }

  @override
  void setState(String state) =>
      _send(AvatarBridge.setState(state));

  @override
  void play(String clipPath, String id) =>
      _send(AvatarBridge.play(clipPath, id));

  @override
  void stop() => _send(AvatarBridge.stop());

  @override
  void emote(String name) => _send(AvatarBridge.emote(name));

  /// Closes the event stream; called when the call screen is disposed.
  void dispose() => _messages.close();
}

/// The daemon base URL with trailing slashes removed.
///
/// `<serverUrl>/call` with a trailing slash would be `//call`, which the
/// daemon answers with 404 - and the call would then degrade to the app's
/// clip player with no visible reason.
String avatarBaseUrl(String serverUrl) => serverUrl.replaceFirst(RegExp(r'/+$'), '');

/// Hosts the daemon's avatar page in a WebView and binds it to [avatar].
///
/// The page is loaded from `<serverUrl>/call` and navigation is restricted to
/// that origin: cleartext traffic is allowed app-wide (the daemon URL is
/// user-configurable, so no per-host network security config can exist at
/// build time), and the origin check here is the enforceable part.
class AvatarWebView extends StatefulWidget {
  const AvatarWebView({
    super.key,
    required this.avatar,
    required this.serverUrl,
  });

  final WebViewAvatar avatar;
  final String serverUrl;

  @override
  State<AvatarWebView> createState() => _AvatarWebViewState();
}

class _AvatarWebViewState extends State<AvatarWebView> {
  late final WebViewController _controller;

  @override
  void initState() {
    super.initState();
    final base = avatarBaseUrl(widget.serverUrl);
    final origin = Uri.tryParse(base)?.origin;
    final validOrigin = origin != null && origin != 'null';
    // The daemon serves the page from its origin root; joining on the origin
    // (never `base + '/' + path`) is what keeps `/call` from becoming `//call`.
    final callUri = Uri.parse('${validOrigin ? origin : base}/call');
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        AvatarBridge.channel,
        onMessageReceived: widget.avatar.handlePlatformMessage,
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            final target = Uri.tryParse(request.url);
            final sameOrigin =
                validOrigin && target != null && target.origin == origin;
            if (!sameOrigin) {
              debugPrint(
                '[call/avatar] blocked navigation to ${request.url} '
                '(allowed origin: $origin)',
              );
            }
            return sameOrigin
                ? NavigationDecision.navigate
                : NavigationDecision.prevent;
          },
          onPageStarted: (url) {
            debugPrint('[call/avatar] page started: $url');
            widget.avatar.pageStarted();
          },
          onPageFinished: (url) {
            debugPrint('[call/avatar] page finished: $url');
            widget.avatar.pageFinished();
          },
          onHttpError: (error) {
            final status = error.response?.statusCode;
            final uri = error.request?.uri;
            debugPrint('[call/avatar] HTTP $status: $uri');
            if (status != null &&
                status >= 400 &&
                uri.toString() == callUri.toString()) {
              widget.avatar.handlePageError('HTTP $status loading /call');
            }
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame == false) return;
            debugPrint(
              '[call/avatar] page error: ${error.description} '
              '(code ${error.errorCode})',
            );
            widget.avatar.handlePageError(error.description);
          },
        ),
      );

    // Must be set before any media plays; the Android implementation is the
    // only place this setting exists.
    final platform = controller.platform;
    if (platform is AndroidWebViewController) {
      unawaited(platform.setMediaPlaybackRequiresUserGesture(false));
    }

    // Attach before loading: the page posts `ready` as soon as its script
    // runs, and a token sent before the controller is attached would be lost.
    widget.avatar.attach(controller);
    _controller = controller;

    if (!validOrigin) {
      debugPrint('[call/avatar] invalid server URL: ${widget.serverUrl}');
      widget.avatar.handlePageError('invalid server URL: ${widget.serverUrl}');
      return;
    }
    unawaited(controller.loadRequest(callUri));
  }

  @override
  Widget build(BuildContext context) => WebViewWidget(controller: _controller);
}
