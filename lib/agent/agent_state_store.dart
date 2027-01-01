import 'package:shared_preferences/shared_preferences.dart';

import 'agent_backend.dart';

/// Remembers the last agent backend that succeeded per host, so auto mode
/// returns to the same backend a host used before.
class AgentStateStore {
  const AgentStateStore();

  static const _lastPrefix = 'agent.last.v1.';

  Future<AgentBackendId?> lastBackend(String hostId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_lastPrefix$hostId');
      return switch (raw) {
        'opencode' => AgentBackendId.opencode,
        'dsh' => AgentBackendId.dsh,
        _ => null,
      };
    } catch (_) {
      return null;
    }
  }

  Future<void> setLastBackend(String hostId, AgentBackendId backend) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_lastPrefix$hostId', backend.name);
    } catch (_) {}
  }
}
