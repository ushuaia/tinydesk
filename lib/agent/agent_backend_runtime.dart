import '../core/app_language.dart';
import '../core/connection_state.dart';
import '../data/host.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_errors.dart';
import '../ssh/tunnel_session.dart';
import 'agent_backend.dart';
import 'dsh_runtime.dart';

/// A ready agent backend served through a loopback forward on this device.
class AgentEndpoint {
  const AgentEndpoint({
    required this.backend,
    required this.origin,
    required this.localPort,
    required this.remotePort,
    this.tokenUrl,
  });

  final AgentBackendId backend;

  /// Loopback origin the embedded WebView talks to.
  final String origin;

  final int localPort;
  final int remotePort;

  /// dsh only: launch URL with the process token; never persisted.
  final String? tokenUrl;
}

/// One agent backend implementation (opencode / DeepSeek Harness).
abstract class AgentBackendRuntime {
  AgentBackendId get id;

  int localPortFor(Host host);

  String originFor(Host host);

  /// Starts or reuses the backend on [session], binds its local forward and
  /// verifies it answers.
  Future<AgentEndpoint> ensure({
    required TunnelSession session,
    required Host host,
    required bool autoStart,
    required void Function(ConnectionPhase phase) onPhase,
  });
}

/// The set of supported agent backends plus candidate ordering rules.
class AgentBackends {
  const AgentBackends({
    this.opencode = const OpencodeAgentBackend(),
    this.dsh = const DshAgentBackend(),
  });

  final AgentBackendRuntime opencode;
  final AgentBackendRuntime dsh;

  AgentBackendRuntime of(AgentBackendId id) => switch (id) {
    AgentBackendId.opencode => opencode,
    AgentBackendId.dsh => dsh,
  };

  /// Selection order for [preference].
  ///
  /// An explicit preference only tries that backend. Auto (`null`) tries the
  /// last successful backend first, then prefers OpenCode over dsh.
  List<AgentBackendRuntime> candidates(
    AgentPreference preference,
    AgentBackendId? last,
  ) {
    final explicit = preference.backend;
    if (explicit != null) return [of(explicit)];
    final order = <AgentBackendId>[
      ?last,
      AgentBackendId.opencode,
      AgentBackendId.dsh,
    ];
    final seen = <AgentBackendId>{};
    return [
      for (final id in order)
        if (seen.add(id)) of(id),
    ];
  }
}

class OpencodeAgentBackend implements AgentBackendRuntime {
  const OpencodeAgentBackend();

  @override
  AgentBackendId get id => AgentBackendId.opencode;

  @override
  int localPortFor(Host host) => host.localPort;

  @override
  String originFor(Host host) => 'http://127.0.0.1:${host.localPort}';

  @override
  Future<AgentEndpoint> ensure({
    required TunnelSession session,
    required Host host,
    required bool autoStart,
    required void Function(ConnectionPhase phase) onPhase,
  }) async {
    final origin = originFor(host);
    final support = session is OpencodeHostSupport
        ? session as OpencodeHostSupport
        : null;

    // Test doubles / minimal sessions only expose the original generic API.
    if (support == null) {
      onPhase(ConnectionPhase.probing);
      var status = await session.probe(origin);
      if (status == ServerStatus.offline && autoStart) {
        onPhase(ConnectionPhase.startingServer);
        await session.startService();
        onPhase(ConnectionPhase.probing);
        status = await session.probe(origin);
      }
      if (status == ServerStatus.offline) {
        throw ServerUnreachable(AppL10n.t.remoteOpencodeUnreachable);
      }
      return AgentEndpoint(
        backend: AgentBackendId.opencode,
        origin: origin,
        localPort: host.localPort,
        remotePort: host.remotePort,
      );
    }

    final int? remotePort;
    if (host.isLocal) {
      remotePort = await _findLocalPort(support, autoStart, onPhase);
    } else {
      remotePort = await _findRemotePort(support, autoStart, onPhase);
    }
    if (remotePort == null) {
      throw ServerUnreachable(
        host.isLocal
            ? AppL10n.t.localServiceUnreachable
            : AppL10n.t.remoteOpencodeUnreachable,
      );
    }

    await support.openAgentForward(
      localPort: host.localPort,
      remotePort: remotePort,
    );
    onPhase(ConnectionPhase.probing);
    final status = await session.probe(origin);
    if (status == ServerStatus.offline) {
      throw ServerUnreachable(
        host.isLocal
            ? AppL10n.t.localServiceUnreachable
            : AppL10n.t.remoteOpencodeUnreachable,
      );
    }
    return AgentEndpoint(
      backend: AgentBackendId.opencode,
      origin: origin,
      localPort: host.localPort,
      remotePort: remotePort,
    );
  }

  /// Local opencode may be mid-upgrade (the CLI and service disappear for a
  /// few seconds), so retry around that window instead of failing the whole
  /// connect at once.
  Future<int?> _findLocalPort(
    OpencodeHostSupport support,
    bool autoStart,
    void Function(ConnectionPhase) onPhase,
  ) async {
    if (!autoStart) {
      return support.findOpencodePort();
    }
    var startFailures = 0;
    for (var attempt = 0; attempt < 10; attempt++) {
      final port = await support.findOpencodePort();
      if (port != null) return port;
      if (attempt < 3) {
        onPhase(ConnectionPhase.startingServer);
        try {
          await support.startOpencodeService();
        } catch (_) {
          startFailures++;
        }
        onPhase(ConnectionPhase.probing);
        final afterStart = await support.findOpencodePort();
        if (afterStart != null) return afterStart;
      }
      if (startFailures >= 3) break;
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    return null;
  }

  Future<int?> _findRemotePort(
    OpencodeHostSupport support,
    bool autoStart,
    void Function(ConnectionPhase) onPhase,
  ) async {
    var port = await support.findOpencodePort();
    if (port != null) return port;
    if (!autoStart) return null;
    onPhase(ConnectionPhase.startingServer);
    await support.startOpencodeService();
    onPhase(ConnectionPhase.probing);
    port = await support.findOpencodePort();
    return port;
  }
}

class DshAgentBackend implements AgentBackendRuntime {
  const DshAgentBackend();

  @override
  AgentBackendId get id => AgentBackendId.dsh;

  @override
  int localPortFor(Host host) => host.dshLocalPort;

  @override
  String originFor(Host host) => 'http://127.0.0.1:${host.dshLocalPort}';

  @override
  Future<AgentEndpoint> ensure({
    required TunnelSession session,
    required Host host,
    required bool autoStart,
    required void Function(ConnectionPhase phase) onPhase,
  }) async {
    onPhase(ConnectionPhase.probing);
    final handle = await DshRuntime.ensure(
      session: session,
      host: host,
      autoStart: autoStart,
    );
    return AgentEndpoint(
      backend: AgentBackendId.dsh,
      origin: handle.localOrigin,
      localPort: handle.localPort,
      remotePort: handle.remotePort,
      tokenUrl: handle.tokenUrl,
    );
  }
}
