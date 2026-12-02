/// Conversation id in an opencode web UI route.
///
/// Handles both `/session/<id>` and the multi-server form
/// `/server/<encoded>/session/<id>`; query strings are ignored.
String? sessionIdFromRoute(String? url) {
  if (url == null) return null;
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  final segments = uri.pathSegments;
  final marker = segments.indexOf('session');
  if (marker < 0 || marker + 1 >= segments.length) return null;
  final id = segments[marker + 1];
  return id.isEmpty ? null : id;
}

/// Origin plus the `/server/<encoded>` prefix, so a session opened from a
/// prefixed route stays on the same server.
String? serverBase(String? url) {
  final uri = url == null ? null : Uri.tryParse(url);
  if (uri == null) return null;
  final segments = uri.pathSegments;
  final server = segments.indexOf('server');
  if (server >= 0 && segments.length > server + 1) {
    return '${uri.origin}/server/${segments[server + 1]}';
  }
  return uri.origin;
}

/// The next conversation to open when the web UI's own tab shortcut did not
/// fire (older builds without session tabs). Cycles through [visited] in the
/// order the user opened them and returns null when there is nothing to
/// switch to.
String? nextVisitedSession(List<String> visited, String? current) {
  if (visited.length < 2) return null;
  final index = current == null ? -1 : visited.indexOf(current);
  final next = visited[(index + 1) % visited.length];
  return next == current ? null : next;
}
