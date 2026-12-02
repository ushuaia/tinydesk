import 'dart:async';

import '../core/app_language.dart';

import 'package:flutter/foundation.dart';

import '../data/host.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_errors.dart';
import '../ssh/ssh_connector.dart';
import '../ssh/ssh_errors.dart';
import '../ssh/tunnel_session.dart';
import '../data/local_session.dart';
import 'connection_state.dart';

/// Owns one host's SSH tunnel. It connects **once** per attempt and never
/// retries on its own: this server treats repeated auth attempts as rate
/// limiting, so a failed connection stops and the user presses "retry".
class ConnectionController extends ValueNotifier<ConnectionSnapshot> {
  ConnectionController({
    TunnelOpener? opener,
    this.connectTimeout = const Duration(seconds: 90),
    this.keepAliveInterval = const Duration(seconds: 30),
    this.keepAliveTimeout = const Duration(seconds: 20),
    this.retryCooldown = const Duration(seconds: 5),
  }) : _opener = opener ?? openSshTunnel,
       super(const ConnectionSnapshot(phase: ConnectionPhase.idle));

  final Duration connectTimeout;
  final Duration keepAliveInterval;
  final Duration keepAliveTimeout;

  /// Minimum gap between a failed attempt and the next one. A window focus
  /// change or a double tap must never become a burst of auth attempts — the
  /// server treats those as abuse and starts aborting.
  final Duration retryCooldown;

  final TunnelOpener _opener;
  bool _keepAliveBusy = false;

  TunnelSession? _session;
  Timer? _keepAliveTimer;
  bool _manualDisconnect = false;
  bool _connecting = false;
  bool _disposed = false;
  DateTime? _lastFailureAt;

  ConnectionSnapshot get state => value;

  TunnelSession? get session => _session;

  set state(ConnectionSnapshot snapshot) {
    if (_disposed) return;
    value = snapshot;
  }

  @override
  void dispose() {
    _disposed = true;
    _keepAliveTimer?.cancel();
    super.dispose();
  }

  Future<void> connect(
    Host host,
    String privateKey, {
    String? passphrase,
    UnknownHostKeyHandler? onUnknownHostKey,
    HostKeyChangedHandler? onHostKeyChanged,
  }) async {
    if (_connecting) return;
    final now = DateTime.now();
    if (_lastFailureAt != null &&
        now.difference(_lastFailureAt!) < retryCooldown) {
      debugPrint('connect skipped (cooldown, ${host.name})');
      return;
    }
    _connecting = true;
    debugPrint('connect start (${host.name})');
    _manualDisconnect = false;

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
      _set(ConnectionPhase.probing);

      final baseUrl = 'http://127.0.0.1:${host.localPort}';
      var status = await session.probe(baseUrl);

      if (status == ServerStatus.offline && host.autoStartServer) {
        _set(ConnectionPhase.startingServer);
        await _withDeadline(session.startService());
        status = await session.probe(baseUrl);
      }

      if (status == ServerStatus.offline) {
        debugPrint('connect: probe offline for ${host.name} ($baseUrl)');
        throw ServerUnreachable(AppL10n.t.remoteOpencodeUnreachable);
      }
      debugPrint('connect: probe ok for ${host.name}');

      _lastFailureAt = null;
      state = state.copyWith(phase: ConnectionPhase.ready);
      _startKeepAlive();
    } on SshError catch (error) {
      debugPrint('connect failed (ssh ${host.name}): ${error.userMessage}');
      _fail(error.userMessage);
    } on OpencodeError catch (error) {
      debugPrint(
        'connect failed (opencode ${host.name}): ${error.userMessage}',
      );
      _fail(error.userMessage);
    } catch (error) {
      debugPrint('connect failed (${host.name}): $error');
      _fail(AppL10n.t.connectionFailed(error.toString()));
    } finally {
      _connecting = false;
    }
  }

  void _fail(String message) {
    if (_manualDisconnect) return;
    _lastFailureAt = DateTime.now();
    unawaited(_closeSession());
    state = ConnectionSnapshot(phase: ConnectionPhase.failed, message: message);
  }

  /// The tunnel closed underneath us. Stop and let the user reconnect; do not
  /// auto-retry (that is what triggered the server's rate limiting).
  Future<void> _handleClosed(TunnelSession session) async {
    if (_manualDisconnect || _session != session) return;
    _session = null;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    await session.close();
    _lastFailureAt = DateTime.now();
    state = ConnectionSnapshot(
      phase: ConnectionPhase.failed,
      message: AppL10n.t.connectionLost,
    );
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
    } finally {
      _keepAliveBusy = false;
    }
  }

  Future<void> _closeSession() async {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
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
    await _closeSession();
    state = const ConnectionSnapshot(phase: ConnectionPhase.idle);
  }
}
