import 'dart:async';

import '../core/app_language.dart';

import 'package:flutter/widgets.dart';

import '../agent/agent_backend.dart';
import '../data/host.dart';
import '../data/host_repository.dart';
import '../data/open_sessions_store.dart';
import '../data/private_key_store.dart';
import '../session/file_browser_controller.dart';
import '../session/terminal_controller.dart';
import '../platform/background_task.dart';
import '../core/connection_controller.dart';
import '../core/connection_state.dart';
import 'host_session.dart';
import 'browser_controller.dart';
import 'todo_controller.dart';
import 'window_chrome.dart';

/// App-scoped owner of every open host session.
///
/// Unlike the old single-connection design, each host owns a [HostSession]
/// (connection + terminal) that survives host switching and page navigation.
/// Only an explicit [closeSession] tears a session down.
class AppSessionManager extends ChangeNotifier with WidgetsBindingObserver {
  AppSessionManager({
    ConnectionController Function()? connectionFactory,
    this.backgroundTasks = true,
    OpenSessionsStore? openSessionsStore,
  }) : _connectionFactory = connectionFactory ?? ConnectionController.new,
       _store = openSessionsStore ?? OpenSessionsStore() {
    WidgetsBinding.instance.addObserver(this);
  }

  final bool backgroundTasks;
  final ConnectionController Function() _connectionFactory;
  final OpenSessionsStore _store;
  final BackgroundTask _backgroundTask = BackgroundTask();

  final Map<String, HostSession> _sessions = {};
  final List<String> _order = [];
  final Map<String, VoidCallback> _connectionListeners = {};
  final Map<String, VoidCallback> _fileBrowserListeners = {};
  final Map<String, VoidCallback> _todoListeners = {};
  final Map<String, VoidCallback> _browserListeners = {};

  String? _activeHostId;
  Timer? _backgroundPulse;
  bool _backgroundStarted = false;
  bool _disposed = false;
  bool _restored = false;

  /// Hosts that were healthy when the app last went to the background. On
  /// resume only these get a reconnect chain — never a host that was already
  /// failed, and never one that was never connected.
  final Map<String, bool> _readyBeforeBackground = {};

  // Lazily created placeholders so legacy getters stay non-null before any
  // session exists (used by tests and the floating terminal ball).
  ConnectionController? _idleConnection;
  TerminalController? _idleTerminal;

  /// Open sessions in the order they were opened.
  List<HostSession> get sessions => [
    for (final id in _order)
      if (_sessions[id] != null) _sessions[id]!,
  ];

  HostSession? get activeSession =>
      _activeHostId == null ? null : _sessions[_activeHostId];

  Host? get activeHost => activeSession?.host;

  bool get isReady => activeSession?.isReady ?? false;

  bool isActiveHost(String hostId) => _activeHostId == hostId;

  bool hasSession(String hostId) => _sessions.containsKey(hostId);

  HostSession? sessionOf(String hostId) => _sessions[hostId];

  ConnectionPhase? phaseOf(String hostId) => _sessions[hostId]?.phase;

  /// Legacy accessor: the active session's connection.
  ConnectionController get connection =>
      activeSession?.connection ?? (_idleConnection ??= ConnectionController());

  /// Legacy accessor: the active session's terminal.
  TerminalController get terminal {
    final session = activeSession;
    if (session != null) return session.terminal;
    final idle = _idleTerminal ??= TerminalController(
      sessionProvider: () => null,
    );
    if (!_idleTerminalListening) {
      _idleTerminalListening = true;
      idle.addListener(_notify);
    }
    return idle;
  }

  bool _idleTerminalListening = false;

  /// The active session's floating file browser, or null when no session is
  /// open. Unlike the terminal there is no idle instance: the ball only
  /// exists after a host is opened.
  FileBrowserController? get fileBrowser => activeSession?.fileBrowser;

  FileBrowserController? fileBrowserOf(String hostId) =>
      _sessions[hostId]?.fileBrowser;

  /// The active host's floating To-dos window.
  TodoController? get todo => activeSession?.todo;

  TodoController? todoOf(String hostId) => _sessions[hostId]?.todo;

  /// The active host's floating intranet browser.
  BrowserController? get browser => activeSession?.browser;

  BrowserController? browserOf(String hostId) => _sessions[hostId]?.browser;

  /// Minimizes every expanded overlay so the main workspace (chat) shows.
  void showWorkspace() {
    final session = activeSession;
    if (session == null) return;
    session.terminal.minimize();
    session.browser.minimize();
    session.fileBrowser.minimize();
    session.todo.minimize();
    _notify();
  }

  /// Shows the floating file browser for the active host and collapses the
  /// terminal window: both are full-screen overlays, so only one stays open.
  void showFileBrowser() {
    final session = activeSession;
    if (session == null) return;
    session.terminal.minimize();
    session.todo.minimize();
    session.browser.minimize();
    session.fileBrowser.show();
  }

  /// Shows the floating intranet browser for the active host. Only one of
  /// the full-screen overlays stays expanded at a time.
  void showBrowser() {
    final session = activeSession;
    if (session == null) return;
    session.terminal.minimize();
    session.todo.minimize();
    session.fileBrowser.minimize();
    session.browser.show();
    _notify();
  }

  /// Shows the floating To-dos window for the active host. Only one of the
  /// full-screen overlays stays expanded at a time.
  void showTodo() {
    final session = activeSession;
    if (session == null) return;
    session.terminal.minimize();
    session.fileBrowser.minimize();
    session.browser.minimize();
    session.todo.show();
    _notify();
  }

  /// Handles an app-level back gesture: an expanded file browser minimizes
  /// instead of letting the gesture fall through to the workspace.
  bool handleFileBrowserBack() {
    final controller = fileBrowser;
    if (controller == null || !controller.expanded) return false;
    controller.minimize();
    return true;
  }

  /// Back gesture for the To-dos window: minimize instead of leaving.
  bool handleTodoBack() {
    final controller = todo;
    if (controller == null || !controller.expanded) return false;
    controller.minimize();
    return true;
  }

  /// Handles a system back gesture: the browser page can dismiss the compact
  /// address editor first; otherwise an expanded window minimizes.
  bool handleBrowserBack() {
    final controller = browser;
    if (controller == null) return false;
    return controller.handleBack();
  }

  /// Cmd+~: cycles through the main page and every open overlay (terminal /
  /// file browser). Returns the stop it moved to, or null when no overlay is
  /// open (the shortcut then does nothing).
  Future<FrontWindow?> cycleOverlay() async {
    final session = activeSession;
    if (session == null) return null;
    final current = frontWindowOf(
      session.terminal,
      session.fileBrowser,
      session.todo,
      session.browser,
    );
    final next = nextOverlayStep(
      terminalOpen: session.terminal.visible,
      browserOpen: session.fileBrowser.visible,
      todoOpen: session.todo.visible,
      webOpen: session.browser.visible,
      current: current,
    );
    if (next == null) return null;
    switch (next) {
      case FrontWindow.terminal:
        await showTerminal();
        session.terminal.focusNode.requestFocus();
      case FrontWindow.fileBrowser:
        showFileBrowser();
      case FrontWindow.todo:
        showTodo();
      case FrontWindow.browser:
        showBrowser();
      case FrontWindow.none:
        switch (current) {
          case FrontWindow.terminal:
            session.terminal.minimize();
          case FrontWindow.fileBrowser:
            session.fileBrowser.minimize();
          case FrontWindow.todo:
            session.todo.minimize();
          case FrontWindow.browser:
            session.browser.minimize();
          case FrontWindow.none:
            break;
        }
    }
    return next;
  }

  /// Shows the terminal for the active host and collapses the file browser.
  Future<void> showTerminal() async {
    final session = activeSession;
    if (session == null) {
      await terminal.show();
      return;
    }
    session.fileBrowser.minimize();
    session.todo.minimize();
    session.browser.minimize();
    await session.terminal.show();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Opens (or re-activates) a host session and makes it the active one.
  ///
  /// Existing sessions are never torn down here — this is the multi-session
  /// behaviour: switching hosts keeps every other connection and terminal
  /// alive.
  Future<HostSession> openHost(
    Host host,
    String privateKey, {
    String? passphrase,
    bool connect = true,
    bool persist = true,
  }) async {
    var session = _sessions[host.id];
    if (session == null) {
      session = HostSession(
        host: host,
        connection: _connectionFactory(),
        privateKey: privateKey,
        passphrase: passphrase,
      );
      _sessions[host.id] = session;
      _order.add(host.id);
      final s = session;
      void connectionListener() => _onSessionChanged(s);
      void terminalListener() => _notify();
      void fileBrowserListener() => _notify();
      void todoListener() => _notify();
      void browserListener() => _notify();
      _connectionListeners[host.id] = connectionListener;
      _fileBrowserListeners[host.id] = fileBrowserListener;
      _todoListeners[host.id] = todoListener;
      _browserListeners[host.id] = browserListener;
      session.connection.addListener(connectionListener);
      // HostSession fans out notifications from every shell tab (including
      // tabs added later), so listening once per session is enough.
      session.onTerminalsChanged = terminalListener;
      session.fileBrowser.addListener(fileBrowserListener);
      session.todo.addListener(todoListener);
      session.browser.addListener(browserListener);
    } else {
      session.host = host;
      session.privateKey = privateKey;
      session.passphrase = passphrase;
    }
    _activeHostId = host.id;
    _notify();
    if (persist) await _persist();

    if (connect) {
      final phase = session.connection.state.phase;
      if (phase == ConnectionPhase.idle || phase == ConnectionPhase.failed) {
        unawaited(
          session.connection.connect(host, privateKey, passphrase: passphrase),
        );
      }
    }
    return session;
  }

  /// Legacy API: connect and wait for the connection attempt to finish.
  Future<void> connect(
    Host host,
    String privateKey, {
    String? passphrase,
  }) async {
    if (_disposed) return;
    final session = await openHost(
      host,
      privateKey,
      passphrase: passphrase,
      connect: false,
    );
    if (session.connection.state.phase == ConnectionPhase.ready) {
      _notify();
      return;
    }
    await session.connection.connect(host, privateKey, passphrase: passphrase);
  }

  int _sessionCycleRequest = 0;

  /// Increments when the user asks to switch opencode sessions (Cmd+L); the
  /// workspace view listens and forwards it to the visible host's web view.
  int get sessionCycleRequest => _sessionCycleRequest;

  void requestSessionCycle() {
    _sessionCycleRequest++;
    _notify();
  }

  /// Cmd+K: switches to the next open host session (wraps around).
  void cycleHost() {
    if (_order.length < 2) return;
    final current = _order.indexOf(_activeHostId ?? '');
    final next = _order[(current + 1) % _order.length];
    activate(next);
  }

  void activate(String hostId) {
    if (!_sessions.containsKey(hostId) || _activeHostId == hostId) return;
    _activeHostId = hostId;
    _notify();
    unawaited(_persist());
  }

  Future<void> retry([String? hostId]) async {
    if (_disposed) return;
    final session = hostId == null ? activeSession : _sessions[hostId];
    if (session == null) return;
    await session.connection.connect(
      session.host,
      session.privateKey,
      passphrase: session.passphrase,
    );
  }

  /// Applies a host edit that only affects agent selection: an explicit
  /// backend switches the live tunnel immediately (the tunnel stays up), an
  /// auto preference is just remembered for the next selection/reconnect.
  /// Throws when the requested backend cannot be started; the current
  /// backend keeps serving in that case.
  Future<void> applyHostAgent(Host updatedHost) async {
    final session = _sessions[updatedHost.id];
    if (session == null) return;
    final target = updatedHost.agentPreference.backend;
    if (target != null && session.isReady) {
      await session.connection.switchAgent(updatedHost, target);
    } else {
      session.connection.updateHost(updatedHost);
    }
    session.host = updatedHost;
    _notify();
  }

  /// Legacy API: disconnect the active session.
  Future<void> disconnect() async {
    final hostId = _activeHostId;
    if (hostId == null) return;
    await closeSession(hostId);
  }

  /// Explicitly closes one host session: kills its terminal shell and
  /// disconnects the tunnel. Other sessions are untouched.
  Future<void> closeSession(String hostId) async {
    if (_disposed) return;
    final index = _order.indexOf(hostId);
    final session = _sessions.remove(hostId);
    _order.remove(hostId);
    _readyBeforeBackground.remove(hostId);
    if (session == null) return;
    final connectionListener = _connectionListeners.remove(hostId);
    final fileBrowserListener = _fileBrowserListeners.remove(hostId);
    final todoListener = _todoListeners.remove(hostId);
    final browserListener = _browserListeners.remove(hostId);
    if (connectionListener != null) {
      session.connection.removeListener(connectionListener);
    }
    session.onTerminalsChanged = null;
    if (fileBrowserListener != null) {
      session.fileBrowser.removeListener(fileBrowserListener);
    }
    if (todoListener != null) {
      session.todo.removeListener(todoListener);
    }
    if (browserListener != null) {
      session.browser.removeListener(browserListener);
    }
    await session.close();
    session.disposeTerminals();
    session.fileBrowser.dispose();
    session.todo.dispose();
    session.browser.dispose();
    session.connection.dispose();
    if (_activeHostId == hostId) {
      // Stay next to where the tab was: the tab that slid into its slot, or
      // the previous one when the closed tab was last.
      if (_order.isEmpty) {
        _activeHostId = null;
      } else {
        final slot = index < 0 ? _order.length - 1 : index;
        _activeHostId = _order[slot.clamp(0, _order.length - 1)];
      }
    }
    await _syncBackgroundTask();
    _notify();
    await _persist();
  }

  Future<void> openTerminal() async {
    if (_disposed) return;
    final session = activeSession;
    if (session == null || !session.isReady) {
      throw StateError(AppL10n.t.connectionNotReady);
    }
    await session.terminal.show();
  }

  /// Restores the sessions that were open when the app last exited.
  Future<void> restore({
    required HostRepository repository,
    required PrivateKeyStore keyStore,
  }) async {
    if (_disposed || _restored) return;
    _restored = true;
    final saved = await _store.load();
    if (saved.isEmpty) return;

    final hosts = await repository.all();
    final byId = {for (final host in hosts) host.id: host};
    for (final id in saved.hostIds) {
      final host = byId[id];
      if (host == null) continue;
      var key = '';
      String? passphrase;
      if (!host.isLocal) {
        final pair = await keyStore.read(id, hasPassphrase: host.hasPassphrase);
        if (pair == null) continue;
        key = pair.$1;
        passphrase = pair.$2;
      }
      await openHost(
        host,
        key,
        passphrase: passphrase,
        connect: false,
        persist: false,
      );
    }
    if (saved.activeHostId != null &&
        _sessions.containsKey(saved.activeHostId)) {
      _activeHostId = saved.activeHostId;
    }
    _notify();
    await _persist();

    // Kick all connections in parallel; each session reports its own state.
    for (final session in sessions) {
      unawaited(
        session.connection.connect(
          session.host,
          session.privateKey,
          passphrase: session.passphrase,
        ),
      );
    }
  }

  Future<void> _persist() async {
    await _store.save(
      OpenSessionsSnapshot(
        hostIds: List.of(_order),
        activeHostId: _activeHostId,
      ),
    );
  }

  void _onSessionChanged(HostSession session) {
    if (_disposed || !_sessions.containsKey(session.host.id)) return;
    if (session.connection.state.phase == ConnectionPhase.ready) {
      unawaited(_ensureBackgroundTask());
      for (final terminal in session.terminals.toList()) {
        terminal.onConnectionReady();
      }
      // The old shell may close slightly after the SSH reconnect completes.
      Future<void>.delayed(const Duration(seconds: 1), () {
        if (!_disposed &&
            _sessions.containsKey(session.host.id) &&
            session.connection.state.phase == ConnectionPhase.ready) {
          for (final terminal in session.terminals.toList()) {
            terminal.onConnectionReady();
          }
        }
      });
    }
    _notify();
  }

  Future<void> _syncBackgroundTask() async {
    if (!backgroundTasks) return;
    if (_sessions.isEmpty) {
      _backgroundPulse?.cancel();
      _backgroundPulse = null;
      if (_backgroundStarted) {
        _backgroundStarted = false;
        try {
          await _backgroundTask.stop();
        } catch (_) {}
      }
      return;
    }
    if (_sessions.values.any((session) => session.isReady)) {
      await _ensureBackgroundTask();
    }
  }

  Future<void> _ensureBackgroundTask({int attempt = 0}) async {
    if (_disposed || !backgroundTasks || _backgroundStarted) return;
    try {
      await _backgroundTask.start();
      _backgroundStarted = true;
      _backgroundPulse?.cancel();
      _backgroundPulse = Timer.periodic(const Duration(minutes: 5), (_) {
        unawaited(
          _backgroundTask.update().catchError((Object error) {
            debugPrint('OCBG update failed: $error');
          }),
        );
      });
    } catch (error) {
      debugPrint('OCBG start failed: $error');
      if (attempt < 2 && !_disposed && _sessions.isNotEmpty) {
        await Future<void>.delayed(const Duration(seconds: 1));
        await _ensureBackgroundTask(attempt: attempt + 1);
      }
    }
  }

  Future<void> _resumeBackgroundTask() async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    if (_disposed || _sessions.isEmpty) return;
    if (!_backgroundStarted) {
      await _ensureBackgroundTask();
      return;
    }
    if (_disposed) return;
    try {
      await _backgroundTask.update();
    } catch (error) {
      debugPrint('OCBG resume failed: $error');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    if (state != AppLifecycleState.resumed) {
      // Remember which hosts were healthy when the app went away. Only those
      // are allowed to reconnect on resume: focus changes must not turn a
      // failed session into a burst of auth attempts.
      for (final session in _sessions.values) {
        _readyBeforeBackground[session.host.id] =
            session.phase == ConnectionPhase.ready;
      }
      return;
    }

    // Back in the foreground: if a host was healthy before and its tunnel is
    // now dead, hand it to the bounded reconnect chain. A host that is still
    // ready (simple window focus change) is untouched.
    for (final session in _sessions.values) {
      final wasReady = _readyBeforeBackground.remove(session.host.id) ?? false;
      if (wasReady && session.phase == ConnectionPhase.failed) {
        session.connection.resumeIfDropped();
      }
    }
    _readyBeforeBackground.clear();
    // Keep the background task fresh.
    unawaited(_resumeBackgroundTask());
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _backgroundPulse?.cancel();
    for (final session in _sessions.values) {
      final connectionListener = _connectionListeners[session.host.id];
      final fileBrowserListener = _fileBrowserListeners[session.host.id];
      final todoListener = _todoListeners[session.host.id];
      final browserListener = _browserListeners[session.host.id];
      if (connectionListener != null) {
        session.connection.removeListener(connectionListener);
      }
      session.onTerminalsChanged = null;
      if (fileBrowserListener != null) {
        session.fileBrowser.removeListener(fileBrowserListener);
      }
      if (todoListener != null) {
        session.todo.removeListener(todoListener);
      }
      if (browserListener != null) {
        session.browser.removeListener(browserListener);
      }
      unawaited(session.connection.disconnect());
      session.disposeTerminals();
      session.fileBrowser.dispose();
      session.todo.dispose();
      session.browser.dispose();
      session.connection.dispose();
    }
    _sessions.clear();
    _order.clear();
    _idleTerminal?.dispose();
    _idleConnection?.dispose();
    if (backgroundTasks) {
      unawaited(_backgroundTask.stop().catchError((_) {}));
    }
    super.dispose();
  }
}
