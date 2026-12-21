/// Mutable bearer token shared between the auth controller and the API client.
///
/// The two never depend on each other: [AuthController] writes the current
/// token here, and the `ApiClient` reads it per request through its
/// `tokenProvider`.
class AuthTokenHolder {
  String? token;
}
