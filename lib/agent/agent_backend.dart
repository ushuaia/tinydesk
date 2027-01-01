/// Agent backends TinyDesk can host for a host.
enum AgentBackendId { opencode, dsh }

/// Per-host preference for which agent backend to use.
enum AgentPreference { auto, opencode, dsh }

extension AgentPreferenceX on AgentPreference {
  /// Explicit backend selected by this preference, or null for auto.
  AgentBackendId? get backend => switch (this) {
    AgentPreference.opencode => AgentBackendId.opencode,
    AgentPreference.dsh => AgentBackendId.dsh,
    AgentPreference.auto => null,
  };

  static AgentPreference parse(String? raw) {
    return switch (raw) {
      'opencode' => AgentPreference.opencode,
      'dsh' => AgentPreference.dsh,
      _ => AgentPreference.auto,
    };
  }
}

extension AgentBackendIdX on AgentBackendId {
  String get storageKey => name;

  AgentPreference get preference => switch (this) {
    AgentBackendId.opencode => AgentPreference.opencode,
    AgentBackendId.dsh => AgentPreference.dsh,
  };
}
