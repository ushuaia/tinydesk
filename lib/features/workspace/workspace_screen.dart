import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../../core/app_language.dart';
import '../../session/app_session_manager.dart';
import '../../core/connection_state.dart';
import '../../session/host_session.dart';
import '../../data/app_settings.dart';
import '../../data/workspace_session.dart';
import '../../data/favorite_sync.dart';
import '../../data/host.dart';
import '../../data/host_repository.dart';
import '../../data/private_key_store.dart';
import '../../data/workspace_state_store.dart';
import '../../agent/agent_backend.dart';
import '../../agent/agent_backend_runtime.dart';
import '../../agent/agent_cookie_tracker.dart';
import '../../agent/dsh_cli.dart';
import '../../opencode/opencode_auth_store.dart';
import '../../opencode/opencode_cli.dart';
import '../../opencode/opencode_errors.dart';
import '../../platform/web_data.dart';
import '../../ssh/tunnel_session.dart';
import '../connect/connect_page.dart';
import '../documents/document_opener.dart';
import '../documents/favorites_page.dart';
import '../hosts/host_list_screen.dart';
import 'dsh_upgrade_dialog.dart';
import 'opencode_upgrade_dialog.dart';
import 'session_cycle.dart';
import 'workspace_scripts.dart';
import 'workspace_page.dart';

/// Multi-host workspace container.
///
/// Every open session keeps its own web view in an [IndexedStack]; switching
/// hosts only changes the visible index, so page state, cookies, scroll
/// position and editing drafts survive switches. Sessions themselves are
/// owned by [AppSessionManager] and are only closed explicitly.
class WorkspaceScreen extends StatefulWidget {
  const WorkspaceScreen({
    super.key,
    required this.session,
    required this.language,
    this.initialHostId,
    required this.repository,
    required this.keyStore,
  });

  final AppSessionManager session;
  final AppLanguageController language;
  final String? initialHostId;
  final HostRepository repository;
  final PrivateKeyStore keyStore;

  @override
  State<WorkspaceScreen> createState() => _WorkspaceScreenState();
}

class _WorkspaceScreenState extends State<WorkspaceScreen> {
  final Map<String, GlobalKey<_HostWorkspaceViewState>> _viewKeys = {};
  bool _showHosts = false;
  String? _lastActiveHostId;
  int _lastSessionCycleRequest = 0;

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_onManagerChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final initialHostId = widget.initialHostId;
      if (mounted &&
          initialHostId != null &&
          widget.session.hasSession(initialHostId)) {
        widget.session.activate(initialHostId);
      }
    });
  }

  void _onManagerChanged() {
    if (!mounted) return;
    final activeId = widget.session.activeSession?.host.id;
    // Cmd+K changed the host: return from the new-tab page to the session.
    if (activeId != _lastActiveHostId) {
      _lastActiveHostId = activeId;
      if (_showHosts && widget.session.sessions.isNotEmpty) {
        _showHosts = false;
      }
    }
    // Cmd+L: forward the session-cycle request to the visible web view.
    final request = widget.session.sessionCycleRequest;
    if (request != _lastSessionCycleRequest) {
      _lastSessionCycleRequest = request;
      if (activeId != null) {
        unawaited(
          _keyFor(activeId).currentState?.cycleSession() ?? Future.value(),
        );
      }
    }
    setState(() {});
  }

  GlobalKey<_HostWorkspaceViewState> _keyFor(String hostId) =>
      _viewKeys.putIfAbsent(hostId, GlobalKey<_HostWorkspaceViewState>.new);

  Future<void> _closeTab(String hostId) async {
    final session = widget.session.sessions
        .where((s) => s.host.id == hostId)
        .firstOrNull;
    if (session == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(AppL10n.t.closeTabTitle(session.host.name)),
        content: Text(AppL10n.t.closeTabBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(AppL10n.t.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(AppL10n.t.close),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await widget.session.closeSession(hostId);
  }

  Future<void> _handleBack(String hostId) async {
    if (_showHosts) {
      setState(() => _showHosts = false);
      return;
    }
    // Floating overlays sit above the web view: back minimizes the top one
    // before the web view or the host list react.
    if (widget.session.handleBrowserBack()) return;
    if (widget.session.handleTodoBack()) return;
    if (widget.session.handleFileBrowserBack()) return;
    final handled = await _keyFor(hostId).currentState?.handleBack() ?? false;
    // The workspace is the app root: leaving it means showing the embedded
    // host list (the session launcher), not popping a route.
    if (!handled && mounted) setState(() => _showHosts = true);
  }

  Future<void> _openAgentMenu() async {
    final session = widget.session.activeSession;
    final tunnel = session?.connection.session;
    if (session == null || tunnel == null || !session.isReady) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(AppL10n.t.connectionNotReady)));
      return;
    }
    final result = await showModalBottomSheet<_AgentMenuResult>(
      context: context,
      builder: (_) => _AgentMenuSheet(
        host: session.host,
        activeBackend: session.connection.activeBackend,
        tunnel: tunnel,
      ),
    );
    if (!mounted || result == null) return;
    if (result.action == _AgentMenuAction.upgradeOpencode) {
      await showDialog<void>(
        context: context,
        builder: (_) => OpencodeUpgradeDialog(session: tunnel),
      );
      return;
    }
    if (result.action == _AgentMenuAction.upgradeDsh) {
      await showDialog<void>(
        context: context,
        builder: (_) => DshUpgradeDialog(
          session: tunnel,
          onRestart: () => session.connection.refreshActiveAgent(),
        ),
      );
      return;
    }
    final preference = result.preference;
    if (preference != null) {
      await _applyAgentPreference(session, preference);
    }
  }

  Future<void> _applyAgentPreference(
    HostSession session,
    AgentPreference preference,
  ) async {
    final host = session.host;
    final updated = host.copyWith(agentPreference: preference);
    final ready = session.isReady;
    try {
      if (preference == AgentPreference.auto) {
        await widget.repository.upsert(updated);
        await widget.session.applyHostAgent(updated);
      } else if (ready) {
        // Switching is live: the SSH tunnel and other windows stay untouched.
        await widget.session.applyHostAgent(updated);
        await widget.repository.upsert(updated);
      } else {
        await widget.repository.upsert(updated);
        await widget.session.applyHostAgent(updated);
        await widget.session.retry(host.id);
      }
    } catch (error) {
      if (!mounted) return;
      final message = switch (error) {
        StateError(:final message) => message,
        OpencodeError(:final userMessage) => userMessage,
        _ => error.toString(),
      };
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppL10n.t.agentSwitchFailed(message))),
      );
    }
  }

  Future<void> _openTerminal(HostSession session) async {
    if (!session.isReady) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(AppL10n.t.connectionNotReady)));
      return;
    }
    await widget.session.showTerminal();
  }

  /// Recent documents live behind their own toolbar tool, independent of
  /// the host navigation module.
  Future<void> _openFavorites() async {
    final opener = DocumentOpener(
      repository: widget.repository,
      keyStore: widget.keyStore,
      manager: widget.session,
    );
    final hosts = await widget.repository.all();
    final hostNames = {for (final host in hosts) host.id: host.name};
    if (!mounted) return;
    final sync = FavoriteSync(manager: widget.session);
    final index = sync.index;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => FavoritesPage(
          load: index.load,
          sync: sync.syncAll,
          onOpen: (doc) => opener.open(context, doc),
          onRemove: (doc) =>
              index.remove(hostId: doc.hostId ?? '', path: doc.path),
          onClear: index.clearAll,
          subtitleFor: (doc) =>
              '${hostNames[doc.hostId] ?? AppL10n.t.unknownHost} · ${doc.path}',
        ),
      ),
    );
  }

  /// The embedded host list is the session launcher (Chrome-style "new tab"
  /// page): picking a host opens or activates its session and switches the
  /// content area back to the session views.
  Widget _hostListPanel() {
    return HostListScreen(
      repository: widget.repository,
      keyStore: widget.keyStore,
      language: widget.language,
      embedded: true,
      onHostOpened: () {
        if (mounted) setState(() => _showHosts = false);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final manager = widget.session;
    final sessions = manager.sessions;
    final empty = sessions.isEmpty;
    final showList = _showHosts || empty;
    final active = manager.activeSession ?? sessions.firstOrNull;
    final activeIndex = active == null
        ? 0
        : sessions
              .indexWhere((session) => session.host.id == active.host.id)
              .clamp(0, sessions.length - 1);
    final panelOpen = _showHosts || empty;
    return WorkspacePage(
      snapshot:
          active?.snapshot ??
          const ConnectionSnapshot(phase: ConnectionPhase.idle),
      tabs: [
        for (final session in sessions)
          WorkspaceTab(
            hostId: session.host.id,
            name: session.host.name,
            phase: session.phase,
          ),
      ],
      activeHostId: panelOpen ? WorkspacePage.newTabHostId : active?.host.id,
      // The tool buttons belong to a session; the new-tab page hides them.
      showSessionActions: !panelOpen,
      onSelectTab: (hostId) {
        setState(() => _showHosts = false);
        manager.activate(hostId);
      },
      onCloseTab: (hostId) => unawaited(_closeTab(hostId)),
      onAddHost: () {
        if (panelOpen) return; // the new-tab page is already showing
        setState(() => _showHosts = true);
      },
      // System back (mobile gesture) keeps the tiered behaviour.
      onBack: active == null
          ? null
          : () => unawaited(_handleBack(active.host.id)),
      onFiles: () {
        if (active == null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(AppL10n.t.noOpenSessions)));
          return;
        }
        unawaited(
          _keyFor(active.host.id).currentState?.openFiles() ??
              Future<void>.value(),
        );
      },
      onDocuments: () => unawaited(_openFavorites()),
      onTodo: () {
        if (active == null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(AppL10n.t.noOpenSessions)));
          return;
        }
        widget.session.showTodo();
      },
      onBrowser: () {
        if (active == null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(AppL10n.t.noOpenSessions)));
          return;
        }
        widget.session.showBrowser();
      },
      onAgent: () => unawaited(_openAgentMenu()),
      onTerminal: () {
        if (active == null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(AppL10n.t.noOpenSessions)));
          return;
        }
        unawaited(_openTerminal(active));
      },
      onReload: active == null
          ? null
          : () => unawaited(
              _keyFor(active.host.id).currentState?.reloadHost() ??
                  Future<void>.value(),
            ),
      onRetry: active == null
          ? null
          : () => unawaited(manager.retry(active.host.id)),
      body: showList
          ? _hostListPanel()
          : IndexedStack(
              index: activeIndex,
              children: [
                for (final session in sessions)
                  _HostWorkspaceView(
                    key: _keyFor(session.host.id),
                    manager: manager,
                    session: session,
                    language: widget.language,
                    active: !panelOpen && active?.host.id == session.host.id,
                  ),
              ],
            ),
    );
  }

  @override
  void dispose() {
    widget.session.removeListener(_onManagerChanged);
    super.dispose();
  }
}

/// One host's web view and connection-driven UI.
class _HostWorkspaceView extends StatefulWidget {
  const _HostWorkspaceView({
    super.key,
    required this.manager,
    required this.session,
    required this.language,
    required this.active,
  });

  final AppSessionManager manager;
  final HostSession session;
  final AppLanguageController language;

  /// Whether this host's tab is currently displayed. Used to re-validate a
  /// dsh cookie that another host's dsh instance may have overwritten.
  final bool active;

  @override
  State<_HostWorkspaceView> createState() => _HostWorkspaceViewState();
}

/// Authentication flow of one embedded agent web UI.
enum _WorkspaceAuth {
  /// Resolving the stored cookie / preparing the page.
  checking,

  /// The page can be opened with the cookie the WebView already holds.
  verified,

  /// A one-time pairing link (opencode) or token URL (dsh) is driving login.
  pairing,

  /// Something failed; the view shows the reason and a retry action.
  failed,
}

/// State that belongs to one (host, backend) pair. Keeping a page per backend
/// preserves the WebView, scroll position, visited sessions and restore URL of
/// the other backend while the user switches between opencode and dsh.
class _AgentPage {
  _AgentPage(this.backend);

  final AgentBackendId backend;
  WebViewController? webView;
  String? currentUrl;

  /// Conversations visited through opencode's web UI, for the Cmd+L fallback.
  final List<String> visitedSessions = [];
  bool cyclingSession = false;

  String? savedUrl;
  bool savedUrlLoaded = false;
  Timer? saveUrlDebounce;

  _WorkspaceAuth auth = _WorkspaceAuth.checking;
  String? target;
  String? failure;
  bool entered = false;
  String? loginUrl;

  /// Generation counter for opencode login/auth flows; bumping it cancels
  /// any polling loop still waiting on an older page load.
  int opencodeFlow = 0;
  int opencodeBusyFlow = -1;

  String pageState = 'unknown';
  int webRetries = 0;
  bool webRetrying = false;
  final List<String> events = [];

  // DeepSeek Harness token exchange state.
  bool dshExchanging = false;
  bool dshCompleting = false;
  Map<String, String> dshCookiesBefore = const {};
  String? dshToken;
  String? dshReturnUrl;
}

class _HostWorkspaceViewState extends State<_HostWorkspaceView> {
  final AppSettings _settings = AppSettings();
  final WorkspaceStateStore _stateStore = WorkspaceStateStore();
  bool _languageListenerAdded = false;
  bool _autoBlurKeyboard = true;
  final Map<AgentBackendId, _AgentPage> _pages = {};
  int _authProbeSeq = 0;
  final Map<int, Completer<({bool ok, String? token})>> _authProbeWaiters =
      {};

  HostSession get _session => widget.session;
  Host get _host => _session.host;

  AgentBackendId? get _activeBackend => _session.connection.activeBackend;

  _AgentPage _pageFor(AgentBackendId backend) =>
      _pages.putIfAbsent(backend, () => _AgentPage(backend));

  int _localPortFor(AgentBackendId backend) =>
      backend == AgentBackendId.opencode ? _host.localPort : _host.dshLocalPort;

  String _originFor(AgentBackendId backend) =>
      'http://127.0.0.1:${_localPortFor(backend)}';

  @override
  void initState() {
    super.initState();
    _session.connection.addListener(_onStateChanged);
    // No automatic reconnect: opening a host that is not connected shows the
    // error page with an explicit Retry button. restore()/openHost already
    // kicked the normal connect on app start / host open.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _onStateChanged();
    });
    _ensureLanguageListener();
  }

  @override
  void didUpdateWidget(covariant _HostWorkspaceView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.language, widget.language)) {
      if (_languageListenerAdded) {
        oldWidget.language.removeListener(_onLanguageChanged);
        _languageListenerAdded = false;
      }
      _ensureLanguageListener();
    }
    if (!oldWidget.active && widget.active) {
      _onBecameActive();
    }
  }

  void _ensureLanguageListener() {
    if (_languageListenerAdded) return;
    _languageListenerAdded = true;
    widget.language.addListener(_onLanguageChanged);
  }

  void _onLanguageChanged() {
    for (final page in _pages.values) {
      if (page.backend != AgentBackendId.opencode) continue;
      final webView = page.webView;
      if (webView == null) continue;
      webView.runJavaScript(
        workspaceLanguageScript(widget.language.resolvedCode),
      );
    }
  }

  void _onStateChanged() {
    final snapshot = _session.connection.state;
    if (snapshot.phase == ConnectionPhase.ready) {
      final backend = _session.connection.activeBackend;
      if (backend != null) {
        final page = _pageFor(backend);
        if (!page.entered) {
          page.entered = true;
          unawaited(
            _enterWorkspace(page).timeout(
              const Duration(seconds: 45),
              onTimeout: () => _fail(page, AppL10n.t.connectionLost),
            ),
          );
        } else if (backend == AgentBackendId.dsh &&
            page.auth == _WorkspaceAuth.verified) {
          unawaited(_revalidateDsh(page));
        }
      }
    } else {
      for (final page in _pages.values) {
        page.entered = false;
        page.dshExchanging = false;
        page.opencodeFlow++;
        page.loginUrl = null;
      }
    }
    if (mounted) setState(() {});
  }

  /// The host tab became visible again. Another host's dsh instance shares
  /// the 127.0.0.1 cookie domain, so re-check our cookie before the page
  /// starts failing requests.
  void _onBecameActive() {
    final backend = _activeBackend;
    if (backend != AgentBackendId.dsh) return;
    final page = _pages[backend];
    if (page == null || !page.entered) return;
    if (page.auth == _WorkspaceAuth.verified) {
      unawaited(_revalidateDsh(page));
    }
  }

  void _fail(_AgentPage page, String reason) {
    if (!mounted) return;
    setState(() {
      page.auth = _WorkspaceAuth.failed;
      page.failure = reason;
    });
  }

  /// The URL to open after (re)connecting: the saved page when it belongs
  /// to this host's loopback origin, otherwise the UI root.
  Future<String> _restoreTarget(_AgentPage page) async {
    final origin = _originFor(AgentBackendId.opencode);
    if (!page.savedUrlLoaded) {
      page.savedUrl = await _stateStore.loadUrl(_host.id);
      page.savedUrlLoaded = true;
    }
    final saved = page.savedUrl;
    if (isRestorableUrl(saved, _host.localPort)) {
      return saved!;
    }
    return '$origin/';
  }

  void _scheduleSaveUrl(_AgentPage page, String? url) {
    if (url == null || page.auth != _WorkspaceAuth.verified) return;
    if (page.backend == AgentBackendId.dsh && page.dshExchanging) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    // One-time login links (opencode pairing link / dsh token URL) must never
    // be persisted: replaying them later would fail.
    if (isOpencodeLoginUrl(uri)) return;
    final localPort = _localPortFor(page.backend);
    if (uri.host != '127.0.0.1' || uri.port != localPort) return;
    page.saveUrlDebounce?.cancel();
    page.saveUrlDebounce = Timer(const Duration(milliseconds: 600), () {
      if (page.auth != _WorkspaceAuth.verified) return;
      final check = Uri.tryParse(url);
      if (check == null ||
          check.host != '127.0.0.1' ||
          check.port != localPort ||
          isOpencodeLoginUrl(check)) {
        return;
      }
      page.savedUrl = url;
      unawaited(_stateStore.saveUrl(_host.id, url, backend: page.backend));
    });
  }

  Future<void> _ensureWebView(_AgentPage page) async {
    if (page.webView != null) return;
    final controller = _createWebView(page);
    page.webView = controller;
    if (page.backend == AgentBackendId.opencode &&
        defaultTargetPlatform == TargetPlatform.macOS) {
      final platform = controller.platform;
      if (platform is WebKitWebViewController) {
        await platform.addDocumentStartUserScript(
          workspaceWideLayoutWasmPatchScript,
        );
      }
    }
  }

  /// Builds a fresh controller. Rebuilding is the documented last automatic
  /// recovery step, so creation lives in one place.
  WebViewController _createWebView(_AgentPage page) {
    final controller = WebViewController();
    controller
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        'TinyDeskPage',
        onMessageReceived: (message) {
          _onChannelMessage(page, message.message);
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onUrlChange: (change) {
            page.currentUrl = change.url;
            if (page.backend == AgentBackendId.opencode) {
              _rememberVisitedSession(page, change.url);
            }
            _scheduleSaveUrl(page, change.url);
            if (page.backend == AgentBackendId.dsh &&
                page.auth == _WorkspaceAuth.pairing) {
              unawaited(_maybeCompleteDshExchange(page));
            }
          },
          onWebResourceError: (error) {
            debugPrint(
              'OC web error (${page.backend.name}): ${error.errorCode} '
              '${error.description} ${error.url}',
            );
            // -999 (cancelled) and 102 (frame load interrupted by a redirect)
            // are navigation artifacts, not page failures.
            if (error.isForMainFrame == true &&
                error.errorCode != -999 &&
                error.errorCode != 102) {
              unawaited(_webFailed(page, 'page load failed'));
            }
          },
          onPageFinished: (_) {
            if (page.backend == AgentBackendId.opencode) {
              controller.runJavaScript(
                workspaceLanguageScript(widget.language.resolvedCode),
              );
              controller.runJavaScript(workspaceImeGuardScript);
              if (_autoBlurKeyboard) {
                controller.runJavaScript(workspaceKeyboardBridgeScript);
              }
              controller.runJavaScript(workspacePageHealthScript);
              if (page.auth == _WorkspaceAuth.checking) {
                unawaited(_ensureOpencodeAuthenticated(page));
              } else if (page.auth == _WorkspaceAuth.verified &&
                  defaultTargetPlatform == TargetPlatform.macOS) {
                controller.runJavaScript(workspaceWideLayoutScript);
              }
            } else {
              if (page.auth == _WorkspaceAuth.pairing) {
                unawaited(_maybeCompleteDshExchange(page));
              }
              controller.runJavaScript(workspaceImeGuardScript);
              if (_autoBlurKeyboard) {
                controller.runJavaScript(workspaceKeyboardBridgeScript);
              }
            }
          },
        ),
      );
    return controller;
  }

  /// Single entry point for showing this backend's web UI.
  Future<void> _enterWorkspace(_AgentPage page, {bool isRetry = false}) async {
    _autoBlurKeyboard = await _settings.autoBlurKeyboard();
    await _ensureWebView(page);
    if (!mounted) return;
    setState(() {
      page.auth = _WorkspaceAuth.checking;
      page.failure = null;
      if (!isRetry) page.webRetries = 0;
    });

    if (page.backend == AgentBackendId.opencode) {
      await _enterOpencode(page);
    } else {
      await _enterDsh(page);
    }
  }

  Future<void> _enterOpencode(_AgentPage page) async {
    final origin = _originFor(AgentBackendId.opencode);
    page.opencodeFlow++;
    page.loginUrl = null;

    // A server upgrade ships a new front-end bundle under a new asset hash.
    // Detect a changed build and drop the cached web front end while keeping
    // cookies and localStorage, so the view never runs a stale bundle against
    // the new API.
    await _syncFrontendBuild(origin);

    final target = await _restoreTarget(page);
    page.target = target;
    if (!mounted) return;
    // Trust the WebView's persisted credentials: opencode 2.6 stores a
    // session cookie, 2.7+ keeps a token in localStorage. If the page is not
    // authenticated, the auth probe after load starts a fresh pairing flow.
    await page.webView!.loadRequest(Uri.parse(target));
  }

  void _onChannelMessage(_AgentPage page, String raw) {
    if (raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['state'] == 'authprobe') {
        final rawId = decoded['id'];
        final id = rawId is num ? rawId.toInt() : int.tryParse('$rawId');
        final waiter = id == null ? null : _authProbeWaiters[id];
        if (waiter != null && !waiter.isCompleted) {
          final ok = decoded['ok'] == true;
          final rawToken = decoded['token'];
          waiter.complete((
            ok: ok,
            token: rawToken is String && rawToken.isNotEmpty ? rawToken : null,
          ));
        }
        return;
      }
    } catch (_) {}
    if (page.backend == AgentBackendId.opencode) {
      _onPageHealth(page, raw);
    }
  }

  /// Runs the opencode auth probe inside the page: first with the WebView
  /// cookie, then with token values discovered in localStorage/sessionStorage
  /// (opencode 2.7+). This keeps TinyDesk version-agnostic instead of
  /// hard-coding pairing redirects or cookie names.
  Future<({bool ok, String? token})> _probeOpencodeAuth(_AgentPage page) async {
    final webView = page.webView;
    if (webView == null) return (ok: false, token: null);
    final id = ++_authProbeSeq;
    final completer = Completer<({bool ok, String? token})>();
    _authProbeWaiters[id] = completer;
    try {
      await webView.runJavaScript(opencodeAuthProbeScript(id));
    } catch (_) {
      _authProbeWaiters.remove(id);
      return (ok: false, token: null);
    }
    try {
      return await completer.future.timeout(
        const Duration(seconds: 4),
        onTimeout: () => (ok: false, token: null),
      );
    } finally {
      _authProbeWaiters.remove(id);
    }
  }

  Future<void> _ensureOpencodeAuthenticated(_AgentPage page) async {
    if (!mounted || page.backend != AgentBackendId.opencode) return;
    if (page.auth != _WorkspaceAuth.checking) return;
    final flow = page.opencodeFlow;
    if (page.opencodeBusyFlow == flow) return;
    page.opencodeBusyFlow = flow;
    try {
      final result = await _probeOpencodeAuth(page);
      if (!mounted || flow != page.opencodeFlow) return;
      if (result.ok) {
        _markOpencodeVerified(page, token: result.token);
        return;
      }
      await _runOpencodePairing(page, flow);
    } finally {
      if (page.opencodeBusyFlow == flow) page.opencodeBusyFlow = -1;
    }
  }

  /// Requests one fresh pairing link and lets the current opencode web build
  /// perform its own login flow (2.6 sets a cookie after redirecting; 2.7
  /// redirects to `/#pair=` and stores a token in localStorage). We only wait
  /// until the page proves it is authenticated, then restore the target URL.
  Future<void> _runOpencodePairing(_AgentPage page, int flow) async {
    final origin = _originFor(AgentBackendId.opencode);
    _logEvent(page, 'opencode auth required; requesting pair link');
    final pair = await requestPairLink(_session.connection.session, origin);
    if (!mounted || flow != page.opencodeFlow) return;
    if (pair.error != null) {
      _logEvent(page, 'pair link failed: ${pair.error}');
      _fail(page, pair.error!);
      return;
    }
    final link = pair.link;
    final pairUri = link == null ? null : Uri.tryParse(link);
    if (pairUri == null) {
      _logEvent(page, 'pair link missing');
      _fail(page, AppL10n.t.connectionNotReady);
      return;
    }
    page.auth = _WorkspaceAuth.pairing;
    page.loginUrl = link;
    if (mounted) setState(() {});
    await page.webView!.loadRequest(pairUri);

    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (mounted && flow == page.opencodeFlow) {
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (!mounted || flow != page.opencodeFlow) return;
      final result = await _probeOpencodeAuth(page);
      if (!mounted || flow != page.opencodeFlow) return;
      if (result.ok) {
        _logEvent(page, 'opencode pairing succeeded');
        final target = page.target;
        _markOpencodeVerified(page, token: result.token);
        final webView = page.webView;
        if (webView != null &&
            target != null &&
            !_samePageUrl(page.currentUrl, target)) {
          await webView.loadRequest(Uri.parse(target));
        }
        return;
      }
      if (DateTime.now().isAfter(deadline)) break;
    }
    if (!mounted || flow != page.opencodeFlow) return;
    _logEvent(page, 'opencode pairing timed out');
    _fail(page, AppL10n.t.pageLoadFailed);
  }

  void _markOpencodeVerified(_AgentPage page, {String? token}) {
    OpencodeAuthStore.setToken(_host.id, token);
    page.failure = null;
    page.loginUrl = null;
    page.pageState = 'rendered';
    page.webRetries = 0;
    final wasVerified = page.auth == _WorkspaceAuth.verified;
    page.auth = _WorkspaceAuth.verified;
    if (mounted) setState(() {});
    if (!wasVerified &&
        defaultTargetPlatform == TargetPlatform.macOS &&
        page.webView != null) {
      unawaited(page.webView!.runJavaScript(workspaceWideLayoutScript));
    }
  }

  /// Mid-session 401 (expired cookie/token): keep the current route as the
  /// target, fetch a fresh pairing link and let opencode re-authenticate.
  Future<void> _reauthOpencode(_AgentPage page) async {
    if (!mounted || page.backend != AgentBackendId.opencode) return;
    final current = page.currentUrl;
    if (isRestorableUrl(current, _host.localPort)) {
      page.target = current;
    }
    final flow = ++page.opencodeFlow;
    page.opencodeBusyFlow = flow;
    page.auth = _WorkspaceAuth.pairing;
    if (mounted) setState(() {});
    try {
      await _runOpencodePairing(page, flow);
    } finally {
      if (page.opencodeBusyFlow == flow) page.opencodeBusyFlow = -1;
    }
  }

  Future<void> _enterDsh(_AgentPage page) async {
    final endpoint = _session.connection.activeEndpoint;
    final tokenUrl = endpoint?.tokenUrl;
    if (endpoint == null ||
        endpoint.backend != AgentBackendId.dsh ||
        tokenUrl == null) {
      _fail(page, AppL10n.t.connectionNotReady);
      return;
    }
    final origin = endpoint.origin;
    if (!page.savedUrlLoaded) {
      page.savedUrl = await _stateStore.loadUrl(
        _host.id,
        backend: AgentBackendId.dsh,
      );
      page.savedUrlLoaded = true;
    }
    final saved = page.savedUrl;
    final target = isRestorableDshUrl(saved, endpoint.localPort)
        ? saved!
        : '$origin/';
    page.target = target;

    if (await _dshCookieValid(page, endpoint)) {
      page.auth = _WorkspaceAuth.verified;
      page.dshExchanging = false;
      if (!mounted) return;
      setState(() {});
      await page.webView!.loadRequest(Uri.parse(target));
      return;
    }
    await _exchangeDshToken(page, endpoint, targetOverride: target);
  }

  String? _tokenFromUrl(String? url) {
    if (url == null) return null;
    final token = Uri.tryParse(url)?.queryParameters['token'];
    return token == null || token.isEmpty ? null : token;
  }

  Future<bool> _dshCookieValid(_AgentPage page, AgentEndpoint endpoint) async {
    final token = _tokenFromUrl(endpoint.tokenUrl);
    if (token == null || page.dshToken != token) return false;
    final names = await _stateStore.loadDshCookieNames(_host.id);
    if (names.isEmpty) return false;
    final cookies = dshCookiesFrom(
      await const WebData().sessionCookies(endpoint.origin),
    );
    for (final name in names) {
      if (cookies[name] == null || cookies[name]!.isEmpty) return false;
    }
    if (!AgentCookieTracker.matches(_host.id, cookies)) return false;
    // Confirm the cookie still authenticates with the server (e.g. the
    // process restarted or another host overwrote the shared cookie jar).
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client.getUrl(Uri.parse('${endpoint.origin}/'));
      request.followRedirects = false;
      request.headers.set(
        HttpHeaders.cookieHeader,
        [for (final name in names) '$name=${cookies[name]}'].join('; '),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      await response.drain<void>();
      return response.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _exchangeDshToken(
    _AgentPage page,
    AgentEndpoint endpoint, {
    String? returnUrl,
    String? targetOverride,
  }) async {
    final tokenUrl = endpoint.tokenUrl;
    final token = _tokenFromUrl(tokenUrl);
    if (tokenUrl == null || token == null) {
      _fail(page, AppL10n.t.connectionNotReady);
      return;
    }
    if (page.dshExchanging || page.dshCompleting) return;
    final cookiesBefore = dshCookiesFrom(
      await const WebData().sessionCookies(endpoint.origin),
    );
    page.dshCookiesBefore = cookiesBefore;
    page.dshToken = token;
    page.dshReturnUrl = returnUrl;
    if (targetOverride != null) page.target = targetOverride;
    page.dshExchanging = true;
    page.auth = _WorkspaceAuth.pairing;
    if (!mounted) return;
    setState(() {});
    await page.webView!.loadRequest(Uri.parse(tokenUrl));
  }

  /// Waits for the dsh token URL to set its cookie, remembers the actual
  /// cookie names for cleanup and continues to the requested page.
  Future<void> _maybeCompleteDshExchange(_AgentPage page) async {
    if (page.dshCompleting || !page.dshExchanging) return;
    final endpoint = _session.connection.activeEndpoint;
    final isDsh = endpoint?.backend == AgentBackendId.dsh;
    final origin = isDsh
        ? endpoint!.origin
        : 'http://127.0.0.1:${_host.dshLocalPort}';
    final localPort = isDsh ? endpoint!.localPort : _host.dshLocalPort;
    final cookies = dshCookiesFrom(
      await const WebData().sessionCookies(origin),
    );
    if (page.dshCompleting || !page.dshExchanging) return;
    var changed = changedDshCookies(page.dshCookiesBefore, cookies);
    if (changed.isEmpty) {
      // Some dsh builds may reuse a cookie value across token exchanges;
      // once the browser is back on a tokenless page with dsh cookies set,
      // those cookies are the authenticated ones.
      final current = page.currentUrl;
      if (cookies.isNotEmpty && isRestorableDshUrl(current, localPort)) {
        changed = cookies;
      } else {
        return;
      }
    }
    page.dshCompleting = true;
    try {
      final previousNames = await _stateStore.loadDshCookieNames(_host.id);
      for (final name in previousNames) {
        if (!changed.containsKey(name)) {
          await const WebData().clearCookie(name);
        }
      }
      await _stateStore.saveDshCookieNames(_host.id, changed.keys);
      AgentCookieTracker.remember(_host.id, changed);
      page.dshExchanging = false;
      final returnUrl = page.dshReturnUrl;
      page.dshReturnUrl = null;
      page.auth = _WorkspaceAuth.verified;
      page.pageState = 'rendered';
      page.webRetries = 0;
      final candidate = returnUrl ?? page.target;
      final target = isRestorableDshUrl(candidate, localPort)
          ? candidate!
          : '$origin/';
      page.target = target;
      if (mounted) setState(() {});
      final current = page.currentUrl;
      if (!_samePageUrl(current, target)) {
        await page.webView?.loadRequest(Uri.parse(target));
      }
    } finally {
      page.dshCompleting = false;
    }
  }

  bool _samePageUrl(String? a, String b) {
    final ua = Uri.tryParse(a ?? '');
    final ub = Uri.parse(b);
    if (ua == null) return false;
    String pathOf(Uri uri) => uri.path.isEmpty ? '/' : uri.path;
    return ua.scheme == ub.scheme &&
        ua.host == ub.host &&
        ua.port == ub.port &&
        pathOf(ua) == pathOf(ub) &&
        ua.query == ub.query &&
        ua.fragment == ub.fragment;
  }

  Future<void> _revalidateDsh(_AgentPage page) async {
    if (!mounted || page.dshExchanging || page.dshCompleting) return;
    final endpoint = _session.connection.activeEndpoint;
    if (endpoint == null || endpoint.backend != AgentBackendId.dsh) return;
    if (await _dshCookieValid(page, endpoint)) return;
    final current = page.currentUrl;
    final returnUrl = isRestorableDshUrl(current, endpoint.localPort)
        ? current
        : null;
    await _exchangeDshToken(page, endpoint, returnUrl: returnUrl);
  }

  /// The page saw a mid-session `/api` 401 after a previously successful
  /// request: the stored cookie/token expired, so re-authenticate once.
  void _onPageHealth(_AgentPage page, String raw) {
    if (raw.isEmpty) return;
    var state = raw;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['state'] is String) {
        state = decoded['state'] as String;
      }
    } catch (_) {}
    if (state != 'unauthorized') return;
    page.pageState = 'unauthorized';
    _logEvent(page, 'health:unauthorized (session expired)');
    if (page.backend == AgentBackendId.opencode) {
      if (page.auth == _WorkspaceAuth.verified &&
          page.opencodeBusyFlow != page.opencodeFlow) {
        unawaited(_reauthOpencode(page));
      }
    } else {
      unawaited(_webFailed(page, 'session expired'));
    }
  }

  /// Exactly one automatic re-run of the entry flow. A single-use pairing
  /// link or a stale page both resolve by doing this again; a second failure
  /// stops and shows the error page.
  Future<void> _webFailed(_AgentPage page, String reason) async {
    if (!mounted || page.webRetrying) return;
    if (page.webRetries >= 1) {
      _fail(page, AppL10n.t.pageLoadFailed);
      return;
    }
    page.webRetrying = true;
    page.webRetries += 1;
    _logEvent(page, 'web failure ($reason), reloading host');
    try {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (!mounted) return;
      await _reloadHost(page, isRetry: true);
    } finally {
      page.webRetrying = false;
    }
  }

  /// Clear the web cache and run the entry flow again. Used by the single
  /// automatic retry and by the toolbar's refresh button. Cookies and
  /// localStorage are preserved, so the login survives.
  Future<void> _reloadHost(_AgentPage page, {bool isRetry = false}) async {
    if (page.backend == AgentBackendId.opencode) {
      await const WebData().clearWebCache();
    } else {
      // Re-check the dsh process on the existing tunnel: if it died, this
      // restarts it and returns a fresh token URL before we exchange again.
      page.dshExchanging = false;
      page.auth = _WorkspaceAuth.checking;
      try {
        await _session.connection.refreshActiveAgent();
      } catch (error) {
        if (mounted) {
          _fail(
            page,
            error is StateError
                ? error.message
                : error is OpencodeError
                ? error.userMessage
                : error.toString(),
          );
        }
        return;
      }
    }
    if (!mounted) return;
    await _enterWorkspace(page, isRetry: isRetry);
  }

  /// Manual refresh (toolbar and the error page's retry button).
  Future<void> reloadHost() async {
    final backend = _activeBackend;
    if (backend == null) return;
    final page = _pageFor(backend);
    page.webRetries = 0;
    await _reloadHost(page);
  }

  void _logEvent(_AgentPage page, String event) {
    final now = DateTime.now();
    final ts =
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}';
    final tag = '${_host.name}#${_localPortFor(page.backend)}';
    page.events.add('$ts [$tag] $event');
    if (page.events.length > 30) page.events.removeAt(0);
    debugPrint('Agent recover $ts [$tag] $event');
  }

  Future<void> _showDiagnostics() async {
    final backend = _activeBackend ?? AgentBackendId.opencode;
    final origin = _originFor(backend);
    final page = _pages[backend];
    final tunnel = _session.connection.session;
    String? version;
    String? build;
    String? stored;
    if (backend == AgentBackendId.opencode) {
      build = await _fetchFrontendBuild(origin);
      stored = await _stateStore.loadFrontendBuild(_host.id);
      if (tunnel != null) {
        try {
          final cli = await resolveOpencodeCli(tunnel.runCommand);
          if (cli != null) {
            version = parseOpencodeVersion(
              await tunnel.runCommand(cli.command('--version')),
            );
          }
        } catch (_) {}
      }
    } else if (tunnel != null) {
      try {
        final cli = await resolveDshCli(tunnel.runCommand);
        if (cli != null) {
          version = parseDshVersion(
            await tunnel.runCommand(cli.command('--version')),
          );
        }
      } catch (_) {}
    }
    final lines = <String>[
      '${AppL10n.t.diagHost}: ${_host.name} (${_host.id})',
      '${AppL10n.t.diagBackend}: ${backend.name}',
      '${AppL10n.t.diagOrigin}: $origin',
      '${AppL10n.t.diagVersion}: ${version ?? '?'}',
      if (backend == AgentBackendId.opencode)
        '${AppL10n.t.diagBuild}: server=${build ?? '?'} '
            'stored=${stored ?? '?'}',
      '${AppL10n.t.diagState}: ${page?.pageState ?? 'unknown'}, '
          'auth=${page?.auth.name ?? 'checking'}',
      '',
      AppL10n.t.diagEvents,
      ...((page?.events.isEmpty ?? true) ? const <String>['-'] : page!.events),
    ];
    final text = lines.join('\n');
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(AppL10n.t.diagTitle),
        content: SingleChildScrollView(child: SelectableText(text)),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: text));
              Navigator.pop(ctx);
            },
            child: Text(AppL10n.t.copyDiagnostics),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(AppL10n.t.close),
          ),
        ],
      ),
    );
  }

  /// Reads the current front-end build hash from [origin]'s HTML and, when it
  /// differs from the last build this host ran, clears the cached web data.
  /// This keeps the embedded front end in step with the opencode server after
  /// an automatic upgrade, which is the common cause of "no data loads".
  Future<void> _syncFrontendBuild(String origin) async {
    final build = await _fetchFrontendBuild(origin);
    if (build == null) return;
    final previous = await _stateStore.loadFrontendBuild(_host.id);
    if (previous != build) {
      await const WebData().clearWebCache();
      await _stateStore.saveFrontendBuild(_host.id, build);
    }
  }

  Future<String?> _fetchFrontendBuild(String origin) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client.getUrl(Uri.parse('$origin/'));
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      final body = await response.transform(utf8.decoder).join();
      // opencode 2.7+: boot.js?v=<build> (and a page JSON "build" field).
      final modern =
          RegExp(r'boot\.js\?v=([A-Za-z0-9_-]+)').firstMatch(body) ??
          RegExp(r'"build"\s*:\s*"([A-Za-z0-9_-]+)"').firstMatch(body);
      if (modern != null) return modern.group(1);
      // opencode 2.6 and earlier: /_assets/index-<hash>.js
      final legacy = RegExp(r'/_assets/index-([A-Za-z0-9_-]+)\.js')
          .firstMatch(body);
      return legacy?.group(1);
    } catch (_) {
      // Network hiccups should not block entering the workspace.
      return null;
    } finally {
      client.close(force: true);
    }
  }

  @override
  void dispose() {
    for (final page in _pages.values) {
      page.opencodeFlow++;
      page.saveUrlDebounce?.cancel();
    }
    for (final waiter in _authProbeWaiters.values) {
      if (!waiter.isCompleted) waiter.complete((ok: false, token: null));
    }
    _authProbeWaiters.clear();
    _session.connection.removeListener(_onStateChanged);
    if (_languageListenerAdded) {
      _languageListenerAdded = false;
      widget.language.removeListener(_onLanguageChanged);
    }
    // The platform web view is released when this widget leaves the tree;
    // WebViewController intentionally exposes no dispose API.
    super.dispose();
  }

  /// Returns true when the back action was handled inside the web view
  /// (session detail → list), false when the caller should pop the route.
  Future<bool> handleBack() async {
    final backend = _activeBackend;
    if (backend != AgentBackendId.opencode) return false;
    final page = backend == null ? null : _pages[backend];
    final webView = page?.webView;
    if (page == null || webView == null) return false;
    // Back is app-level, not browser-history-based: a session detail view
    // returns to the session list, and from the list (or any other web UI
    // page) we leave the workspace back to the host list.
    final current = Uri.tryParse(page.currentUrl ?? '');
    final inSession =
        current != null && current.pathSegments.contains('session');
    if (inSession) {
      final origin = current.replace(path: '/', query: '', fragment: '');
      page.currentUrl = origin.toString();
      await webView.loadRequest(origin);
      return true;
    }
    return false;
  }

  /// Cmd+L: asks the opencode web UI to switch to its next open session
  /// tab. Tabs (their order and which ones are open) live inside the web UI,
  /// so dispatching its own shortcut keeps the same order the user sees and
  /// never navigates to a conversation that was not opened.
  ///
  /// Builds without session tabs ignore that shortcut, which is why the
  /// remote host looked "stuck" next to the local one. When the route did not
  /// move shortly after the dispatch, fall back to opening the next
  /// conversation this host already visited.
  Future<void> cycleSession() async {
    final backend = _activeBackend;
    if (backend != AgentBackendId.opencode) return;
    final page = backend == null ? null : _pages[backend];
    final webView = page?.webView;
    if (page == null || webView == null || page.cyclingSession) return;
    page.cyclingSession = true;
    try {
      final before = page.currentUrl;
      const script = r"""
      (function () {
        var opts = {
          key: 'ArrowDown',
          code: 'ArrowDown',
          keyCode: 40,
          which: 40,
          altKey: true,
          bubbles: true,
          cancelable: true,
        };
        document.dispatchEvent(new KeyboardEvent('keydown', opts));
        document.dispatchEvent(new KeyboardEvent('keyup', opts));
      })();
    """;
      try {
        await webView.runJavaScript(script);
      } catch (error) {
        debugPrint('[session-cycle] js failed: $error');
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (!mounted || page.currentUrl != before) return;
      final next = nextVisitedSession(
        page.visitedSessions,
        sessionIdFromRoute(before),
      );
      final base = serverBase(before);
      if (next == null || base == null) return;
      await webView.loadRequest(Uri.parse('$base/session/$next'));
    } finally {
      page.cyclingSession = false;
    }
  }

  void _rememberVisitedSession(_AgentPage page, String? url) {
    final id = sessionIdFromRoute(url);
    if (id == null) return;
    page.visitedSessions.remove(id);
    page.visitedSessions.add(id);
  }

  Future<void> openFiles() async {
    // No project-picker dialogs: the floating window shows every host
    // project as a parallel tree root and the user expands what they need.
    if (widget.manager.fileBrowser == null ||
        _session.connection.session == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(AppL10n.t.connectionNotReady)));
      return;
    }
    widget.manager.showFileBrowser();
  }

  void _retryActive() {
    if (_session.connection.state.phase == ConnectionPhase.failed) {
      unawaited(widget.manager.retry(_host.id));
      return;
    }
    unawaited(reloadHost());
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _session.connection.state;
    final activeBackend = _activeBackend;
    final activePage = activeBackend == null ? null : _pages[activeBackend];
    String? failedMessage;
    if (snapshot.phase == ConnectionPhase.failed) {
      failedMessage = snapshot.message ?? AppL10n.t.connectionFailedTitle;
    } else if (activePage?.auth == _WorkspaceAuth.failed) {
      failedMessage = activePage?.failure ?? AppL10n.t.pageLoadFailed;
    }
    final pages = _pages.values.where((p) => p.webView != null).toList();
    if (pages.isEmpty) {
      if (failedMessage != null) {
        return _ErrorBody(
          message: failedMessage,
          onRetry: _retryActive,
          onDiagnostics: () => unawaited(_showDiagnostics()),
        );
      }
      return ConnectView(snapshot: snapshot);
    }
    return Stack(
      children: [
        for (final page in pages)
          Offstage(
            offstage: page.backend != activeBackend,
            child: WebViewWidget(controller: page.webView!),
          ),
        if (failedMessage != null)
          Positioned.fill(
            child: ColoredBox(
              color: Theme.of(context).colorScheme.surface,
              child: _ErrorBody(
                message: failedMessage,
                onRetry: _retryActive,
                onDiagnostics: () => unawaited(_showDiagnostics()),
              ),
            ),
          ),
        if (failedMessage == null &&
            activePage != null &&
            activePage.auth == _WorkspaceAuth.checking)
          const Positioned.fill(
            child: ColoredBox(
              color: Color(0x00000000),
              child: Center(child: CircularProgressIndicator()),
            ),
          ),
      ],
    );
  }
}

class _ErrorBody extends StatelessWidget {
  const _ErrorBody({required this.message, this.onRetry, this.onDiagnostics});

  final String message;
  final VoidCallback? onRetry;
  final VoidCallback? onDiagnostics;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.error_outline,
              size: 48,
              color: Theme.of(context).colorScheme.error,
            ),
            const SizedBox(height: 16),
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyLarge,
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FilledButton(onPressed: onRetry, child: Text(AppL10n.t.retry)),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: onDiagnostics,
                  child: Text(AppL10n.t.diagnostics),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Resolves a one-time pairing link for [origin].
///
/// [OpencodeError]s carry the real reason (opencode missing, pair command
/// failed, ...); keep it instead of collapsing every failure into a generic
/// "connection not ready". Other errors keep the generic message.
Future<({String? link, String? error})> requestPairLink(
  TunnelSession? session,
  String origin,
) async {
  try {
    final link = await session?.createPairLink(origin);
    if (link == null) {
      return (link: null, error: AppL10n.t.connectionNotReady);
    }
    return (link: link, error: null);
  } on OpencodeError catch (error) {
    return (link: null, error: error.userMessage);
  } catch (_) {
    return (link: null, error: AppL10n.t.connectionNotReady);
  }
}

enum _AgentMenuAction { preference, upgradeOpencode, upgradeDsh }

class _AgentMenuResult {
  const _AgentMenuResult.preference(this.preference)
    : action = _AgentMenuAction.preference;
  const _AgentMenuResult.upgradeOpencode()
    : preference = null,
      action = _AgentMenuAction.upgradeOpencode;
  const _AgentMenuResult.upgradeDsh()
    : preference = null,
      action = _AgentMenuAction.upgradeDsh;

  final AgentPreference? preference;
  final _AgentMenuAction action;
}

/// Bottom sheet listing the agent backends for a host, their detected
/// versions and the preference switch actions.
class _AgentMenuSheet extends StatefulWidget {
  const _AgentMenuSheet({
    required this.host,
    required this.activeBackend,
    required this.tunnel,
  });

  final Host host;
  final AgentBackendId? activeBackend;
  final TunnelSession tunnel;

  @override
  State<_AgentMenuSheet> createState() => _AgentMenuSheetState();
}

class _AgentMenuSheetState extends State<_AgentMenuSheet> {
  bool _loading = true;
  String? _opencodeVersion;
  String? _dshVersion;

  @override
  void initState() {
    super.initState();
    _loadVersions();
  }

  Future<void> _loadVersions() async {
    final run = widget.tunnel.runCommand;
    Future<String?> readOpencode() async {
      try {
        final cli = await resolveOpencodeCli(run);
        if (cli == null) return null;
        return parseOpencodeVersion(await run(cli.command('--version')));
      } catch (_) {
        return null;
      }
    }

    Future<String?> readDsh() async {
      try {
        final cli = await resolveDshCli(run);
        if (cli == null) return null;
        return parseDshVersion(await run(cli.command('--version')));
      } catch (_) {
        return null;
      }
    }

    final results = await Future.wait([readOpencode(), readDsh()]);
    if (!mounted) return;
    setState(() {
      _opencodeVersion = results[0];
      _dshVersion = results[1];
      _loading = false;
    });
  }

  String _versionLabel(String? version) {
    if (_loading) return '…';
    if (version == null) return AppL10n.t.agentNotInstalled;
    return 'v$version';
  }

  String _backendLabel(AgentBackendId? backend) => switch (backend) {
    AgentBackendId.opencode => AppL10n.t.agentOpencode,
    AgentBackendId.dsh => AppL10n.t.agentDsh,
    null => AppL10n.t.connectionNotReady,
  };

  Widget _option({
    required AgentPreference preference,
    required String title,
    required String subtitle,
    required IconData icon,
  }) {
    final selected = widget.host.agentPreference == preference;
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: selected ? const Icon(Icons.check) : null,
      onTap: () =>
          Navigator.pop(context, _AgentMenuResult.preference(preference)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final activeVersion = widget.activeBackend == AgentBackendId.opencode
        ? _opencodeVersion
        : _dshVersion;
    final activeLabel =
        '${_backendLabel(widget.activeBackend)}'
        '${activeVersion != null ? ' v$activeVersion' : ''}';
    return SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Row(
                children: [
                  const Icon(Icons.smart_toy_outlined),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.host.name,
                          style: theme.textTheme.titleMedium,
                        ),
                        Text(
                          '${AppL10n.t.diagBackend}: $activeLabel',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            _option(
              preference: AgentPreference.auto,
              title: AppL10n.t.agentAuto,
              subtitle: AppL10n.t.agentAutoSubtitle,
              icon: Icons.auto_awesome,
            ),
            _option(
              preference: AgentPreference.opencode,
              title: AppL10n.t.agentOpencode,
              subtitle: _versionLabel(_opencodeVersion),
              icon: Icons.terminal,
            ),
            _option(
              preference: AgentPreference.dsh,
              title: AppL10n.t.agentDsh,
              subtitle: _versionLabel(_dshVersion),
              icon: Icons.hub_outlined,
            ),
            if (widget.activeBackend == AgentBackendId.opencode) ...[
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.system_update_alt),
                title: Text(AppL10n.t.agentOpencodeUpgrade),
                onTap: () => Navigator.pop(
                  context,
                  const _AgentMenuResult.upgradeOpencode(),
                ),
              ),
            ],
            if (widget.activeBackend == AgentBackendId.dsh) ...[
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.system_update_alt),
                title: Text(AppL10n.t.agentDshUpgrade),
                onTap: () => Navigator.pop(
                  context,
                  const _AgentMenuResult.upgradeDsh(),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
