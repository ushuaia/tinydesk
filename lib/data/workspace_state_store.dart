import 'package:shared_preferences/shared_preferences.dart';

import '../agent/agent_backend.dart';

/// Persists the last opencode page (session URL) per host so switching
/// tabs, reconnecting and restarting the app restore the same scene.
class WorkspaceStateStore {
  static const _urlPrefix = 'workspace.url.v1.';
  static const _frontendPrefix = 'workspace.frontend.v1.';
  static const _dshCookiePrefix = 'workspace.dshCookie.v1.';

  /// OpenCode keeps the legacy key (`workspace.url.v1.<hostId>`) so existing
  /// installs restore their last page after upgrading. Other backends add a
  /// suffix so both backends keep independent restore targets.
  String _urlKey(String hostId, AgentBackendId backend) =>
      backend == AgentBackendId.opencode
      ? '$_urlPrefix$hostId'
      : '$_urlPrefix$hostId.${backend.name}';

  Future<String?> loadUrl(
    String hostId, {
    AgentBackendId backend = AgentBackendId.opencode,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(_urlKey(hostId, backend));
    } catch (_) {
      return null;
    }
  }

  Future<void> saveUrl(
    String hostId,
    String url, {
    AgentBackendId backend = AgentBackendId.opencode,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_urlKey(hostId, backend), url);
    } catch (_) {}
  }

  Future<void> clearUrl(
    String hostId, {
    AgentBackendId backend = AgentBackendId.opencode,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_urlKey(hostId, backend));
    } catch (_) {}
  }

  /// Names of the DeepSeek Harness browser cookies seen for [hostId]; kept so
  /// deleting a host can expire exactly those cookies.
  Future<List<String>> loadDshCookieNames(String hostId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getStringList('$_dshCookiePrefix$hostId') ?? const [];
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveDshCookieNames(String hostId, Iterable<String> names) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('$_dshCookiePrefix$hostId', names.toList());
    } catch (_) {}
  }

  Future<void> clearDshCookieNames(String hostId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('$_dshCookiePrefix$hostId');
    } catch (_) {}
  }

  /// The build hash (the `index-*.js` name) of the last web front end seen
  /// for [hostId]. When it changes, the opencode server upgraded and the
  /// web view cache is stale.
  Future<String?> loadFrontendBuild(String hostId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString('$_frontendPrefix$hostId');
    } catch (_) {
      return null;
    }
  }

  Future<void> saveFrontendBuild(String hostId, String build) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_frontendPrefix$hostId', build);
    } catch (_) {}
  }
}
