/// An error raised by the daemon API boundary.
///
/// [statusCode] is the HTTP status when the daemon answered; it is null for
/// transport failures (socket errors, timeouts) where no response arrived.
class ApiException implements Exception {
  const ApiException({this.statusCode, required this.message, this.body});

  /// A 401 answer: the bearer token was missing or rejected.
  ///
  /// The daemon's own `error` message is kept when it sends one, because
  /// endpoints like `/api/gate` explain a failed password there.
  factory ApiException.unauthorized([Map<String, dynamic>? body]) =>
      ApiException(
        statusCode: 401,
        message: (body?['error'] as String?) ?? 'unauthorized',
        body: body,
      );

  /// No response at all: the daemon is unreachable or the call timed out.
  factory ApiException.network([String message = 'network error']) =>
      ApiException(message: message);

  /// HTTP status of the failed call, or null when no response arrived.
  final int? statusCode;

  /// Human-readable failure reason, preferring the daemon's own message.
  final String message;

  /// The decoded JSON body of an error response, when there was one.
  final Map<String, dynamic>? body;

  /// Whether the daemon rejected the request as unauthenticated.
  bool get isUnauthorized => statusCode == 401;

  /// Whether the call failed before the daemon answered.
  bool get isNetwork => statusCode == null;

  @override
  String toString() => 'ApiException(${statusCode ?? 'network'}): $message';
}
