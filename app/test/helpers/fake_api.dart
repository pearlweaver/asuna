import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:asuna/core/api/api_client.dart';

/// Builds an [ApiClient] backed by a mocked [DioAdapter].
///
/// Pass [token] to simulate a logged-in session; leave it null for an
/// unauthenticated client.
ApiClient fakeApi(DioAdapter adapter, {String? token}) =>
    ApiClient(dio: adapter.dio, tokenProvider: () async => token);
