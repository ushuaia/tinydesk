/// Rules the workspace relies on when reusing a WebView session. Kept pure so
/// the regressions we hit (wrong port's cookie, one-time link persisted as a
/// restore target) stay locked by tests.
library;

/// Name of the opencode session cookie that belongs to [port]. The port in
/// the name is what keeps two hosts' sessions apart in the shared cookie jar.
String sessionCookieName(int port) => 'opencode_session_$port';

/// Picks the session cookie that belongs to [port] from the shared WebView
/// cookie jar. Cookies are named `opencode_session_<port>`; the prefix
/// fallback only guards against a future rename, never against a mismatch.
MapEntry<String, String>? pickSessionCookie(
  Map<String, String> cookies,
  int port,
) {
  final name = sessionCookieName(port);
  final exact = cookies[name];
  if (exact != null && exact.isNotEmpty) {
    return MapEntry(name, exact);
  }
  for (final entry in cookies.entries) {
    if (entry.key.startsWith('opencode_session_') && entry.value.isNotEmpty) {
      return entry;
    }
  }
  return null;
}

/// Whether [uri] is part of an opencode login/pairing handoff (one-time
/// pairing path, `?token=`, or the newer `#pair=`/`#token=` hash).
bool isOpencodeLoginUrl(Uri uri) {
  if (uri.path.startsWith('/auth/connect')) return true;
  if (uri.queryParameters.containsKey('token') ||
      uri.queryParameters.containsKey('pair')) {
    return true;
  }
  final fragment = uri.fragment;
  if (fragment.isEmpty) return false;
  if (fragment == 'pair' || fragment == 'token') return true;
  final params = Uri.splitQueryString(fragment);
  return params.containsKey('pair') || params.containsKey('token');
}

/// Whether [url] may be restored as this host's page. Pairing/login links are
/// one-time and must never be persisted or replayed.
bool isRestorableUrl(String? url, int port) {
  if (url == null) return false;
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  if (uri.host != '127.0.0.1') return false;
  if (uri.port != port) return false;
  if (!uri.path.startsWith('/')) return false;
  if (isOpencodeLoginUrl(uri)) return false;
  return true;
}

/// Cookies that belong to a DeepSeek Harness origin, excluding OpenCode's
/// port-named session cookies that share the 127.0.0.1 domain.
Map<String, String> dshCookiesFrom(Map<String, String> cookies) => {
  for (final entry in cookies.entries)
    if (!entry.key.startsWith('opencode_session_') && entry.value.isNotEmpty)
      entry.key: entry.value,
};

/// Cookies added or changed between [before] and [after].
Map<String, String> changedDshCookies(
  Map<String, String> before,
  Map<String, String> after,
) => {
  for (final entry in after.entries)
    if (!entry.key.startsWith('opencode_session_') &&
        entry.value.isNotEmpty &&
        before[entry.key] != entry.value)
      entry.key: entry.value,
};

/// Whether [url] may be restored as this host's DeepSeek Harness page.
/// Token links only exchange the process token for a cookie and must never be
/// persisted or replayed.
bool isRestorableDshUrl(String? url, int port) {
  if (url == null) return false;
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  if (uri.host != '127.0.0.1') return false;
  if (uri.port != port) return false;
  if (!uri.path.startsWith('/')) return false;
  if (uri.queryParameters.containsKey('token')) return false;
  if (uri.path.startsWith('/auth/connect')) return false;
  return true;
}
