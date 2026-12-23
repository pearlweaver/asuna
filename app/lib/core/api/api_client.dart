import 'package:dio/dio.dart';

import 'api_exception.dart';
import 'data_url.dart';

/// The single HTTP boundary between the app and the daemon.
///
/// Every repository and controller talks to the daemon through this class:
/// it attaches the bearer token per request, applies the timeouts and turns
/// [DioException]s into [ApiException]s.
class ApiClient {
  ApiClient({required Dio dio, Future<String?> Function()? tokenProvider})
    : this._(dio, tokenProvider);

  ApiClient._(this._dio, this._tokenProvider);

  /// Receive timeout for turn calls, which wait on the model.
  static const Duration turnTimeout = Duration(seconds: 1000);

  /// Receive timeout for ordinary calls.
  static const Duration defaultTimeout = Duration(seconds: 30);

  static const Duration _connectTimeout = Duration(seconds: 10);

  final Dio _dio;
  final Future<String?> Function()? _tokenProvider;

  /// GET [path] and decode the JSON object body.
  Future<Map<String, dynamic>> getJson(
    String path, {
    Map<String, dynamic>? query,
  }) async {
    final response = await _send(
      (options) =>
          _dio.get<dynamic>(path, queryParameters: query, options: options),
    );
    return _json(response);
  }

  /// POST [body] to [path] and decode the JSON object body.
  ///
  /// [cancelToken] aborts the request when cancelled, which call mode uses
  /// for hang-up while a turn is in flight.
  Future<Map<String, dynamic>> postJson(
    String path, {
    Object? body,
    Duration? receiveTimeout,
    CancelToken? cancelToken,
  }) async {
    final response = await _send(
      (options) => _dio.post<dynamic>(
        path,
        data: body,
        options: options,
        cancelToken: cancelToken,
      ),
      receiveTimeout: receiveTimeout,
    );
    return _json(response);
  }

  /// POST a multipart [form] to [path] and decode the JSON object body.
  Future<Map<String, dynamic>> postMultipart(
    String path,
    FormData form, {
    Duration? receiveTimeout,
    CancelToken? cancelToken,
  }) async {
    final response = await _send(
      (options) => _dio.post<dynamic>(
        path,
        data: form,
        options: options,
        cancelToken: cancelToken,
      ),
      receiveTimeout: receiveTimeout,
    );
    return _json(response);
  }

  /// GET [path] as raw bytes, for binary downloads.
  ///
  /// `data:` URLs are decoded locally instead of being sent to the daemon:
  /// a sent image chip carries the original `data:image/...;base64,` URL,
  /// not a server path, so there is nothing to GET.
  Future<List<int>> getBytes(String path) async {
    if (path.startsWith('data:')) return decodeDataUrl(path);
    final response = await _send(
      (options) => _dio.get<dynamic>(path, options: options),
      responseType: ResponseType.bytes,
    );
    final data = response.data;
    if (data is List<int>) return data;
    throw ApiException(
      statusCode: response.statusCode,
      message: 'unexpected binary response',
    );
  }

  /// Runs one request with the shared token, timeout and error handling.
  ///
  /// The token is fetched per request and set as a request header; it is
  /// never written into dio's global default headers.
  Future<Response<dynamic>> _send(
    Future<Response<dynamic>> Function(Options options) request, {
    Duration? receiveTimeout,
    ResponseType? responseType,
  }) async {
    final token = await _tokenProvider?.call();
    final options = Options(
      headers: {if (token != null) 'Authorization': 'Bearer $token'},
      receiveTimeout: receiveTimeout ?? defaultTimeout,
      connectTimeout: _connectTimeout,
      responseType: responseType,
    );
    try {
      return await request(options);
    } on DioException catch (e) {
      throw _mapError(e);
    }
  }

  Map<String, dynamic> _json(Response<dynamic> response) {
    final data = response.data;
    if (data == null) return <String, dynamic>{};
    if (data is Map<String, dynamic>) return data;
    if (data is Map) return Map<String, dynamic>.from(data);
    throw ApiException(
      statusCode: response.statusCode,
      message: 'unexpected response body',
    );
  }

  ApiException _mapError(DioException e) {
    final response = e.response;
    if (response == null) {
      return ApiException.network(
        e.message ?? e.error?.toString() ?? 'network error',
      );
    }
    final body = _errorBody(response.data);
    if (response.statusCode == 401) return ApiException.unauthorized(body);
    return ApiException(
      statusCode: response.statusCode,
      message: (body?['error'] as String?) ?? 'request failed',
      body: body,
    );
  }

  Map<String, dynamic>? _errorBody(dynamic data) {
    if (data is Map<String, dynamic>) return data;
    if (data is Map) return Map<String, dynamic>.from(data);
    return null;
  }
}
