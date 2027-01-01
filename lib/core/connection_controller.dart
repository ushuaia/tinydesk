import 'dart:async';

import '../core/app_language.dart';

import 'package:flutter/foundation.dart';

import '../agent/agent_backend.dart';
import '../agent/agent_backend_runtime.dart';
import '../agent/agent_state_store.dart';
import '../agent/dsh_runtime.dart';
import '../data/host.dart';
import '../opencode/opencode_errors.dart';
import '../ssh/ssh_connector.dart';
import '../ssh/ssh_errors.dart';
import '../ssh/tunnel_session.dart';
import '../data/local_session.dart';
import 'connection_state.dart';

/// Owns one host's SSH tunnel.
///
/// A **failed dial is never retried**: the server treats repeated auth
/// attempts as abuse, so a failure stops and the user presses "retry".
/// The one exception is a tunnel that was already established and then died
/// (Wi-Fi switch, sleep, frp restart): that earns a small, bounded reconnect
/// chain — [autoReconnectDelays] attempts, one at a time, then it stops too.
class ConnectionController extends ValueNotifier<ConnectionSnapshot> {
  ConnectionController({
    TunnelOpener? opener,
    AgentBackends? backends,
    AgentStateStore? agentStateStore,
    this.connectTimeout = const Duration(seconds: 90),
    this.keepAliveInterval = const Duration(seconds: 30),
    this.keepAliveTimeout = const Duration(seconds: 20),
    this.retryCooldown = const Duration(seconds: 5),
    this.autoReconnectDelays = const [
      Duration(seconds: 2),
      Duration(seconds: 8),
      Duration(seconds: 30),
    ],
    DateTime Function()? now,
  }) : _opener = opener ?? openSshHostTunnel,
       _backends = backends ?? const AgentBackends(),
       _agentStore = agentStateStore ?? const AgentStateStore(),
       _now = now ?? DateTime.now,
       super(const ConnectionSnapshot(phase: ConnectionPhase.idle));

  final Duration connectTimeout;
  final Duration keepAliveInterval;
  final Duration keepAliveTimeout;

  /// Minimum gap between two **user-initiated** attempts. A window focus
  /// change or a double tap must never become a burst of auth attempts — the
  /// server treats those as abuse and starts aborting. Automatic reconnects
  /// use their own (longer) schedule instead.
  final Duration retryCooldown;

  /// Delays between automatic reconnects after an established tunnel died.
  /// Once the list is exhausted the controller stops and waits for the user;
  /// an empty list disables automatic reconnecting entirely.
  final List<Duration> autoReconnectDelays;

  final TunnelOpener _opener;
  final AgentBackends _backends;
  final AgentStateStore _agentStore;
  final DateTime Function() _now;
  bool _keepAliveBusy = false;

  AgentBackendId? _activeBackend;
  AgentEndpoint? _activeEndpoint;

  /// Which agent backend is currently serving this connection, or null when
  /// no connection is ready.
  AgentBackendId? get activeBackend => _activeBackend;

  /// The ready endpoint of [activeBackend] (origin, dsh token URL, ports).
  AgentEndpoint? get activeEndpoint => _activeEndpoint;

  TunnelSession? _session;
  Timer? _keepAliveTimer;
  bool _manualDisconnect = false;
  bool _connecting = false;
  bool _disposed = false;
  DateTime? _lastFailureAt;

  // Last connect arguments, so a dead tunnel can be re-dialled without the
  // user re-entering anything.
  Host? _lastHost;
  String? _lastKey;
  String? _lastPassphrase;
  UnknownHostKeyHandler? _lastOnUnknownHostKey;
  HostKeyChangedHandler? _lastOnHostKeyChanged;

  Timer? _autoReconnectTimer;
  int _autoReconnectAttempts = 0;

  ConnectionSnapshot get state => value;

  TunnelSession? get session => _session;

  /// Whether a dial/probe attempt is currently in progress.
  bool get isConnecting => _connecting;

  /// How long a manual retry would still be skipped by [retryCooldown].
  /// Zero when a retry is allowed right now.
  Duration get retryCooldownRemaining {
    final failedAt = _lastFailureAt;
    if (failedAt == null) return Duration.zero;
    final elapsed = _now().difference(failedAt);
    if (elapsed >= retryCooldown) return Duration.zero;
    return retryCooldown - elapsed;
  }

  set state(ConnectionSnapshot snapshot) {
    if (_disposed) return;
    value = snapshot;
  }

  @override
  void dispose() {
    _disposed = true;
    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = null;
    _keepAliveTimer?.cancel();
    super.dispose();
  }

  Future<void> connect(
    Host host,
    String privateKey, {
    String? passphrase,
    UnknownHostKeyHandler? onUnknownHostKey,
    HostKeyChangedHandler? onHostKeyChanged,
  }) {
    return _connect(
      host,
      privateKey,
      passphrase: passphrase,
      onUnknownHostKey: onUnknownHostKey,
      onHostKeyChanged: onHostKeyChanged,
      automatic: false,
    );
  }

  Future<void> _connect(
    Host host,
    String privateKey, {
    String? passphrase,
    UnknownHostKeyHandler? onUnknownHostKey,
    HostKeyChangedHandler? onHostKeyChanged,
    required bool automatic,
  }) async {
    if (_connecting) return;
    final now = _now();
    if (!automatic &&
        _lastFailureAt != null &&
        now.difference(_lastFailureAt!) < retryCooldown) {
      debugPrint('connect skipped (cooldown, ${host.name})');
      return;
    }
    if (!automatic) {
      // A user/entry-point attempt starts a fresh budget and supersedes any
      // timer that was already waiting.
      _autoReconnectTimer?.cancel();
      _autoReconnectTimer = null;
      _autoReconnectAttempts = 0;
    }
    _connecting = true;
    debugPrint(
      automatic
          ? 'auto reconnect start (${host.name})'
          : 'connect start (${host.name})',
    );
    _manualDisconnect = false;
    _lastHost = host;
    _lastKey = privateKey;
    _lastPassphrase = passphrase;
    _lastOnUnknownHostKey = onUnknownHostKey;
    _lastOnHostKeyChanged = onHostKeyChanged;

    await _closeSession();

    try {
      _set(
        host.isLocal
            ? ConnectionPhase.tunneling
            : ConnectionPhase.sshConnecting,
      );

      final Future<TunnelSession> opening = host.isLocal
          ? LocalSession.open(host)
          : _opener(
              host,
              privateKey,
              passphrase,
              onUnknownHostKey ?? (_) async => true,
              onHostKeyChanged ?? (_, _) async => false,
            );
      final TunnelSession session = await _withDeadline(opening);
      _session = session;
      unawaited(session.closed.then((_) => _handleClosed(session)));

      _set(ConnectionPhase.tunneling);

      final last = host.agentPreference == AgentPreference.auto
          ? await _agentStore.lastBackend(host.id)
          : null;
      final candidates = _backends.candidates(host.agentPreference, last);
      Object? firstError;
      String? firstMessage;
      AgentEndpoint? endpoint;
      for (final backend in candidates) {
        try {
          endpoint = await _withDeadline(
            backend.ensure(
              session: session,
              host: host,
              autoStart: host.autoStartServer,
              onPhase: _set,
            ),
          );
          break;
        } catch (error) {
          final message = _agentErrorMessage(error);
          debugPrint(
            'connect: ${backend.id.name} failed for ${host.name}: $message',
          );
          if (firstError == null) {
            firstError = error;
            firstMessage = message;
          }
          if (candidates.length == 1) rethrow;
        }
      }
      if (endpoint == null) {
        throw ServerUnreachable(
          firstMessage ?? AppL10n.t.connectionFailedTitle,
          cause: firstError,
        );
      }

      _activeBackend = endpoint.backend;
      _activeEndpoint = endpoint;
      _lastFailureAt = null;
      _autoReconnectAttempts = 0;
      await _agentStore.setLastBackend(host.id, endpoint.backend);
      debugPrint(
        'connect ok for ${host.name} (agent ${endpoint.backend.name})',
      );

      state = state.copyWith(phase: ConnectionPhase.ready);
      _startKeepAlive();
    } on SshError catch (error) {
      debugPrint('connect failed (ssh ${host.name}): ${error.userMessage}');
      _fail(
        error.userMessage,
        automatic: automatic,
        stopAuto: _isPermanent(error),
      );
    } on OpencodeError catch (error) {
      debugPrint(
        'connect failed (opencode ${host.name}): ${error.userMessage}',
      );
      _fail(error.userMessage, automatic: automatic);
    } on DshRuntimeException catch (error) {
      debugPrint('connect failed (dsh ${host.name}): $error');
      _fail(error.toString(), automatic: automatic);
    } catch (error) {
      debugPrint('connect failed (${host.name}): $error');
      _fail(AppL10n.t.connectionFailed(error.toString()), automatic: automatic);
    } finally {
      _connecting = false;
    }
  }

  String _agentErrorMessage(Object error) {
    if (error is OpencodeError) return error.userMessage;
    if (error is DshRuntimeException) return error.toString();
    return error.toString();
  }

  /// Switches this already-open session to [target] without opening a new SSH
  /// connection or disturbing terminal/files/browser windows. The previous
  /// backend stays active if the new one fails to start or probe.
  Future<AgentEndpoint> switchAgent(Host host, AgentBackendId target) async {
    final session = _session;
    if (session == null || state.phase != ConnectionPhase.ready) {
      throw StateError(AppL10n.t.connectionNotReady);
    }
    final previousHost = _lastHost;
    _lastHost = host;
    final current = _activeEndpoint;
    if (_activeBackend == target && current != null) return current;

    try {
      final endpoint = await _backends
          .of(target)
          .ensure(
            session: session,
            host: host,
            autoStart: host.autoStartServer,
            onPhase: (_) {},
          );
      _activeBackend = endpoint.backend;
      _activeEndpoint = endpoint;
      _lastFailureAt = null;
      await _agentStore.setLastBackend(host.id, endpoint.backend);
      state = state.copyWith(phase: ConnectionPhase.ready);
      return endpoint;
    } catch (_) {
      _lastHost = previousHost;
      rethrow;
    }
  }

  /// Keeps the remembered host (including its agent preference) in step with
  /// edits made in the UI so automatic reconnects use the fresh preference.
  void updateHost(Host host) {
    if (_lastHost?.id == host.id || _lastHost == null) {
      _lastHost = host;
    }
  }

  /// Re-ensures the active backend on the existing tunnel. Used for dsh so a
  /// dead web process is restarted and a new token is fetched without
  /// dropping the SSH connection or any other host windows.
  Future<void> refreshActiveAgent() async {
    final host = _lastHost;
    final session = _session;
    final backend = _activeBackend;
    if (host == null ||
        session == null ||
        backend == null ||
        state.phase != ConnectionPhase.ready) {
      throw StateError(AppL10n.t.connectionNotReady);
    }
    final previous = _activeEndpoint;
    final endpoint = await _backends
        .of(backend)
        .ensure(
          session: session,
          host: host,
          autoStart: host.autoStartServer,
          onPhase: (_) {},
        );
    _activeEndpoint = endpoint;
    final changed =
        previous == null ||
        previous.tokenUrl != endpoint.tokenUrl ||
        previous.remotePort != endpoint.remotePort ||
        previous.localPort != endpoint.localPort ||
        previous.origin != endpoint.origin;
    if (changed) {
      state = state.copyWith(phase: ConnectionPhase.ready);
    }
  }

  /// Failures that no number of retries can fix; the auto chain stops at once.
  bool _isPermanent(SshError error) =>
      error is SshAuthAborted ||
      error is SshAuthFailed ||
      error is SshKeyInvalid ||
      error is HostKeyMismatch;

  void _fail(String message, {bool automatic = false, bool stopAuto = false}) {
    if (_manualDisconnect) return;
    _lastFailureAt = _now();
    _activeBackend = null;
    _activeEndpoint = null;
    unawaited(_closeSession());
    state = ConnectionSnapshot(phase: ConnectionPhase.failed, message: message);
    if (automatic && !stopAuto) _scheduleAutoReconnect();
  }

  /// The tunnel closed underneath us. If it had reached ready, give it the
  /// bounded reconnect chain; a session that never became ready stays failed
  /// until the user retries.
  Future<void> _handleClosed(TunnelSession session) async {
    if (_manualDisconnect || _session != session) return;
    final wasReady = state.phase == ConnectionPhase.ready;
    _session = null;
    _activeBackend = null;
    _activeEndpoint = null;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    await session.close();
    _lastFailureAt = _now();
    state = ConnectionSnapshot(
      phase: ConnectionPhase.failed,
      message: AppL10n.t.connectionLost,
    );
    if (wasReady) _scheduleAutoReconnect();
  }

  /// Schedules the next automatic reconnect, or stops once the budget is
  /// exhausted. Only ever called for a tunnel that was already established.
  void _scheduleAutoReconnect() {
    if (_disposed || _manualDisconnect) return;
    if (_autoReconnectAttempts >= autoReconnectDelays.length) {
      debugPrint(
        'auto reconnect: giving up after $_autoReconnectAttempts attempt(s)',
      );
      return;
    }
    final host = _lastHost;
    final key = _lastKey;
    if (host == null || key == null) return;

    final delay = autoReconnectDelays[_autoReconnectAttempts];
    _autoReconnectAttempts++;
    _autoReconnectTimer?.cancel();
    debugPrint(
      'auto reconnect #$_autoReconnectAttempts in ${delay.inMilliseconds}ms '
      '(${host.name})',
    );
    _autoReconnectTimer = Timer(delay, () {
      _autoReconnectTimer = null;
      if (_disposed || _manualDisconnect) return;
      if (state.phase != ConnectionPhase.failed) return;
      unawaited(
        _connect(
          host,
          key,
          passphrase: _lastPassphrase,
          onUnknownHostKey: _lastOnUnknownHostKey,
          onHostKeyChanged: _lastOnHostKeyChanged,
          automatic: true,
        ),
      );
    });
  }

  /// The app returned to the foreground. Give a session that was healthy
  /// before it went to the background one fresh, bounded reconnect chain.
  /// Never retries a session that never connected or that the user closed.
  void resumeIfDropped() {
    if (_disposed || _manualDisconnect) return;
    if (state.phase != ConnectionPhase.failed) return;
    if (_lastHost == null || _lastKey == null) return;
    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = null;
    _autoReconnectAttempts = 0;
    _scheduleAutoReconnect();
  }

  /// Waits for [work] at most [connectTimeout]. A session that arrives after
  /// the deadline is closed, so a hung attempt cannot leak a tunnel.
  Future<T> _withDeadline<T>(Future<T> work) {
    return work.timeout(
      connectTimeout,
      onTimeout: () {
        unawaited(
          work.then((value) async {
            if (value is TunnelSession) await value.close();
          }, onError: (_) {}),
        );
        throw ServerUnreachable(AppL10n.t.connectionTimedOut);
      },
    );
  }

  void _startKeepAlive() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = Timer.periodic(
      keepAliveInterval,
      (_) => _keepAliveOnce(),
    );
  }

  /// One heartbeat. Skipped while the previous one is still in flight, and a
  /// heartbeat that outlives [keepAliveTimeout] counts as a dead link.
  Future<void> _keepAliveOnce() async {
    final session = _session;
    if (session == null || _keepAliveBusy) return;
    _keepAliveBusy = true;
    try {
      await session.keepAlive().timeout(keepAliveTimeout);
    } catch (_) {
      await _handleClosed(session);
      _keepAliveBusy = false;
      return;
    }
    try {
      // Keep the TinyDesk-owned dsh web process alive too; if it died, a
      // fresh process and token URL are picked up without dropping SSH.
      if (session == _session && _activeBackend == AgentBackendId.dsh) {
        final endpoint = _activeEndpoint;
        if (endpoint != null && !await DshClient().probe(endpoint.origin)) {
          await refreshActiveAgent();
        }
      }
    } catch (error) {
      debugPrint('dsh keepalive failed: $error');
    } finally {
      _keepAliveBusy = false;
    }
  }

  Future<void> _closeSession() async {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    _activeBackend = null;
    _activeEndpoint = null;
    final session = _session;
    _session = null;
    await session?.close();
  }

  void _set(ConnectionPhase phase) {
    state = ConnectionSnapshot(phase: phase);
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    _lastFailureAt = null;
    _autoReconnectAttempts = 0;
    _autoReconnectTimer?.cancel();
    _autoReconnectTimer = null;
    await _closeSession();
    state = const ConnectionSnapshot(phase: ConnectionPhase.idle);
  }
}
