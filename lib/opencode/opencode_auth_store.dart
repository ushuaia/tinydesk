/// In-memory bridge for the opencode web token when the embedded page uses
/// the token-based authentication introduced in opencode 2.7. Legacy hosts
/// that still authenticate with cookies simply have no token here.
class OpencodeAuthStore {
  OpencodeAuthStore._();

  static final Map<String, String> _tokens = {};

  static String? tokenFor(String hostId) => _tokens[hostId];

  static void setToken(String hostId, String? token) {
    if (token == null || token.isEmpty) {
      _tokens.remove(hostId);
      return;
    }
    _tokens[hostId] = token;
  }

  static void forget(String hostId) {
    _tokens.remove(hostId);
  }

  static void clearForTests() {
    _tokens.clear();
  }
}
