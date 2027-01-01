/// In-memory record of the cookies TinyDesk last received from a dsh token
/// exchange, per host. WebView cookies share the `127.0.0.1` domain across
/// ports; comparing the current jar against these values tells us when
/// another host's dsh instance overwrote this host's cookie, so we can trade
/// the stored token for a fresh cookie before the page breaks.
class AgentCookieTracker {
  AgentCookieTracker._();

  static final Map<String, Map<String, String>> _cookies = {};

  static void remember(String hostId, Map<String, String> cookies) {
    if (cookies.isEmpty) return;
    _cookies[hostId] = Map<String, String>.of(cookies);
  }

  static bool matches(String hostId, Map<String, String> current) {
    final stored = _cookies[hostId];
    if (stored == null || stored.isEmpty) return false;
    for (final entry in stored.entries) {
      if (current[entry.key] != entry.value) return false;
    }
    return true;
  }

  static void forget(String hostId) {
    _cookies.remove(hostId);
  }

  static void clearForTests() {
    _cookies.clear();
  }
}
