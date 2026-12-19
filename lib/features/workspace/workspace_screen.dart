import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:webview_flutter/webview_flutter.dart';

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
import '../../platform/web_data.dart';
import '../connect/connect_page.dart';
import '../documents/document_opener.dart';
import '../documents/favorites_page.dart';
import '../hosts/host_list_screen.dart';
import 'opencode_upgrade_dialog.dart';
import 'session_cycle.dart';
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

  Future<void> _openUpgrade() async {
    final session = widget.session.activeSession;
    final tunnel = session?.connection.session;
    if (session == null || tunnel == null || !session.isReady) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(AppL10n.t.connectionNotReady)));
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) => OpencodeUpgradeDialog(session: tunnel),
    );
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
      onUpgrade: () => unawaited(_openUpgrade()),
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
  });

  final AppSessionManager manager;
  final HostSession session;
  final AppLanguageController language;

  @override
  State<_HostWorkspaceView> createState() => _HostWorkspaceViewState();
}

/// Authentication flow of the embedded opencode web UI.
enum _WorkspaceAuth {
  /// Resolving the stored cookie / preparing the page.
  checking,

  /// The page can be opened with the cookie the WebView already holds.
  verified,

  /// A one-time pairing link is driving the login in the web UI.
  pairing,

  /// Something failed; the view shows the reason and a retry action.
  failed,
}

class _HostWorkspaceViewState extends State<_HostWorkspaceView> {
  final AppSettings _settings = AppSettings();
  final WorkspaceStateStore _stateStore = WorkspaceStateStore();
  bool _languageListenerAdded = false;
  WebViewController? _webView;
  String? _currentUrl;

  /// Conversations the user opened in this run, in visit order. Cmd+L falls
  /// back to these when the web UI has no session tabs to switch.
  final List<String> _visitedSessions = [];
  bool _cyclingSession = false;
  String? _savedUrl;
  bool _savedUrlLoaded = false;
  Timer? _saveUrlDebounce;
  bool _autoBlurKeyboard = true;

  /// Authentication flow for this host's web view. `failed` is a first-class
  /// state: every failure surfaces a message and a retry entry, so a blank
  /// page can never be the final state.
  _WorkspaceAuth _auth = _WorkspaceAuth.checking;
  String? _target;
  String? _failure;
  bool _entered = false;

  String _pageState = 'unknown';
  int _webRetries = 0;
  bool _webRetrying = false;
  final List<String> _events = [];

  /// 避免进入会话时自动弹出输入法。
  ///
  /// 只处理「页面自动聚焦」：用户主动点过输入框后不再 blur。
  /// SPA 切换会话时重置标记，再尝试收起一次。
  static const _keyboardBridgeScript = r'''
(function () {
  if (window.__ocKeyboardBridge) return;
  window.__ocKeyboardBridge = true;

  var userInteracted = false;
  var lastHref = location.href;

  var originalFocus = HTMLElement.prototype.focus;
  HTMLElement.prototype.focus = function () {
    if (!userInteracted && this.isContentEditable) {
      return;
    }
    return originalFocus.apply(this, arguments);
  };

  document.addEventListener('pointerdown', function (e) {
    var target = e.target;
    if (target && (target.isContentEditable || target.tagName === 'TEXTAREA' || target.tagName === 'INPUT')) {
      userInteracted = true;
    }
  }, true);

  function blurActive() {
    if (userInteracted) return;
    var el = document.activeElement;
    if (el && (el.isContentEditable || el.tagName === 'TEXTAREA' || el.tagName === 'INPUT')) {
      el.blur();
    }
  }

  function checkRoute() {
    if (location.href === lastHref) return;
    lastHref = location.href;
    userInteracted = false;
    setTimeout(blurActive, 0);
  }

  new MutationObserver(checkRoute).observe(document.body, {
    childList: true,
    subtree: true
  });
  setInterval(checkRoute, 400);
  setTimeout(blurActive, 0);
})();
''';

  /// Stops the SPA from treating the Enter that commits a CJK IME
  /// composition as a submit. The IME still commits; the key event is only
  /// kept away from the page's handlers.
  static const _imeGuardScript = r'''
(function () {
  if (window.__ocImeGuard) return;
  window.__ocImeGuard = true;

  var composing = false;
  var lastCompositionEnd = 0;

  window.addEventListener('compositionstart', function () {
    composing = true;
  }, true);

  window.addEventListener('compositionend', function () {
    composing = false;
    lastCompositionEnd = Date.now();
  }, true);

  window.addEventListener('keydown', function (e) {
    var isEnter = e.key === 'Enter' || e.keyCode === 13;
    if (!isEnter) return;
    if (e.ctrlKey || e.metaKey || e.altKey) return;
    var imeEnter = composing || e.isComposing === true || e.keyCode === 229 ||
        (Date.now() - lastCompositionEnd) < 80;
    if (!imeEnter) return;
    // Keep the IME commit but hide the key from submit handlers.
    e.stopImmediatePropagation();
  }, true);
})();
''';

  /// Reports two things:
  /// 1. the single-use pairing error page, and
  /// 2. a mid-session session expiry: a `/api/...` 401 *after* the page has
  ///    already seen a successful `/api` response. That distinction keeps
  ///    startup/pairing 401s from being mistaken for an expired login.
  static const _pageHealthScript = r'''
    (function(){
      if (window.__tdHealthInstalled) return;
      window.__tdHealthInstalled = true;

      function post(state) {
        try {
          TinyDeskPage.postMessage(JSON.stringify({state: state, href: location.href}));
        } catch (e) {}
      }

      function checkPage() {
        try {
          var path = location.pathname || '';
          if (path.indexOf('/auth/connect') === 0) {
            var text = (document.body && document.body.innerText || '')
              .replace(/\s+/g, ' ');
            if (/expired or already used/i.test(text)) post('pairerror');
            return;
          }
          var body = document.body;
          if (body && (body.innerText || '').replace(/\s+/g, '').length > 0) {
            post('ok');
          }
        } catch (e) {}
      }
      setTimeout(checkPage, 1500);
      setInterval(checkPage, 5000);

      var sawApiOk = false;
      var reportedExpired = false;
      function isApi(url) {
        return String(url || '').indexOf('/api/') !== -1;
      }
      function observe(url, status) {
        if (reportedExpired || !isApi(url)) return;
        if (status >= 200 && status < 300) {
          sawApiOk = true;
          return;
        }
        if (status === 401 && sawApiOk) {
          reportedExpired = true;
          post('unauthorized');
        }
      }

      try {
        if (window.fetch && !window.fetch.__tdWrapped) {
          var origFetch = window.fetch;
          var wrappedFetch = function(input, init) {
            var url = typeof input === 'string'
              ? input
              : (input && input.url) || '';
            return origFetch.call(this, input, init).then(function(res) {
              try { observe(url, res && res.status); } catch (e) {}
              return res;
            });
          };
          wrappedFetch.__tdWrapped = true;
          window.fetch = wrappedFetch;
        }
      } catch (e) {}

      try {
        var origOpen = XMLHttpRequest.prototype.open;
        var origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(method, url) {
          this.__tdUrl = url;
          return origOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function() {
          var xhr = this;
          if (!xhr.__tdListen) {
            xhr.__tdListen = true;
            xhr.addEventListener('loadend', function() {
              try { observe(xhr.__tdUrl, xhr.status); } catch (e) {}
            });
          }
          return origSend.apply(this, arguments);
        };
      } catch (e) {}
    })();
  ''';

  /// Desktop windows are wide enough that the web UI's centered max-width
  /// layout wastes space. Mobile keeps its own layout.
  static const _wideLayoutScript = r'''
(function () {
  function apply() {
    if (document.getElementById('oc-wide-layout')) return;
    var style = document.createElement('style');
    style.id = 'oc-wide-layout';
    style.textContent = [
      'html, body { max-width: none !important; width: 100% !important; }',
      '#root { max-width: none !important; width: 100% !important; }',
      'main { max-width: none !important; width: 100% !important; }',
      // opencode uses a fixed 280px + 720px grid; let the content column grow.
      // Keep this scoped so session rows keep their own internal flex layout.
      '.scroll-view__viewport > .grid { max-width: none !important; width: 100% !important; margin-left: 0 !important; margin-right: 0 !important; grid-template-columns: 280px minmax(0, 1fr) !important; }',
      '.scroll-view__viewport section { max-width: none !important; width: 100% !important; }',
      '[class*="max-w-"] { max-width: none !important; }',
      '[class*="mx-auto"] { margin-left: 0 !important; margin-right: 0 !important; }'
    ].join('\n');
    document.head.appendChild(style);
  }

  apply();
  // The SPA may replace the head while routing; re-apply defensively.
  setInterval(apply, 2000);
})();
''';

  HostSession get _session => widget.session;
  Host get _host => _session.host;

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
  }

  void _ensureLanguageListener() {
    if (_languageListenerAdded) return;
    _languageListenerAdded = true;
    widget.language.addListener(_onLanguageChanged);
  }

  void _onLanguageChanged() {
    _syncOpencodeLanguage();
  }

  /// Keeps the embedded opencode web UI in the app language. opencode
  /// reads its own locale from localStorage
  /// (`opencode.global.dat:language`, a `{"locale":"xx"}` JSON). Write it
  /// before use and on switches; the reload inside the script happens
  /// only when the stored locale differs.
  static String _opencodeLanguageScript(String code) =>
      """
    (function(){
      var target = '$code';
      try {
        var raw = localStorage.getItem('opencode.global.dat:language');
        var current = raw ? (JSON.parse(raw).locale || null) : null;
        if (current !== target) {
          localStorage.setItem('opencode.global.dat:language', JSON.stringify({locale: target}));
          location.reload();
        }
      } catch (e) {}
    })();
  """;

  void _syncOpencodeLanguage() {
    if (_webView == null) return;
    _webView?.runJavaScript(
      _opencodeLanguageScript(widget.language.resolvedCode),
    );
  }

  void _onStateChanged() {
    final snapshot = _session.connection.state;
    if (snapshot.phase == ConnectionPhase.ready && !_entered) {
      _entered = true;
      unawaited(
        _enterWorkspace().timeout(
          const Duration(seconds: 45),
          onTimeout: () => _fail(AppL10n.t.connectionLost),
        ),
      );
    } else if (snapshot.phase != ConnectionPhase.ready) {
      _entered = false;
    }
    if (mounted) setState(() {});
  }

  void _fail(String reason) {
    if (!mounted) return;
    setState(() {
      _auth = _WorkspaceAuth.failed;
      _failure = reason;
    });
  }

  /// The URL to open after (re)connecting: the saved page when it belongs
  /// to this host's loopback origin, otherwise the UI root.
  Future<String> _restoreTarget() async {
    if (!_savedUrlLoaded) {
      _savedUrl = await _stateStore.loadUrl(_host.id);
      _savedUrlLoaded = true;
    }
    final saved = _savedUrl;
    if (isRestorableUrl(saved, _host.localPort)) {
      return saved!;
    }
    return 'http://127.0.0.1:${_host.localPort}/';
  }

  void _scheduleSaveUrl(String? url) {
    if (url == null) return;
    // The pairing link is one-time: persisting it would make the next
    // restore navigate to an already-consumed link.
    final uri = Uri.tryParse(url);
    if (uri != null && uri.path.startsWith('/auth/connect')) return;
    _saveUrlDebounce?.cancel();
    _saveUrlDebounce = Timer(const Duration(milliseconds: 600), () {
      final uri = Uri.tryParse(url);
      if (uri == null ||
          uri.host != '127.0.0.1' ||
          uri.port != _host.localPort) {
        return;
      }
      _savedUrl = url;
      unawaited(_stateStore.saveUrl(_host.id, url));
    });
  }

  void _ensureWebView() {
    _webView ??= _createWebView();
  }

  /// Builds a fresh controller. Rebuilding is the documented last automatic
  /// recovery step, so creation lives in one place.
  WebViewController _createWebView() {
    return WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        'TinyDeskPage',
        onMessageReceived: (message) => _onPageHealth(message.message),
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onUrlChange: (change) {
            _currentUrl = change.url;
            _rememberVisitedSession(change.url);
            _scheduleSaveUrl(change.url);
            if (_auth == _WorkspaceAuth.pairing) {
              unawaited(_completePairing(change.url));
            }
          },
          onWebResourceError: (error) {
            debugPrint(
              'OC web error: ${error.errorCode} ${error.description} ${error.url}',
            );
            // -999 is a cancelled navigation (we redirected it ourselves).
            if (error.isForMainFrame == true && error.errorCode != -999) {
              unawaited(_webFailed('page load failed'));
            }
          },
          onPageFinished: (_) {
            if (defaultTargetPlatform == TargetPlatform.macOS) {
              _webView?.runJavaScript(_wideLayoutScript);
            }
            _syncOpencodeLanguage();
            _webView?.runJavaScript(_imeGuardScript);
            if (_autoBlurKeyboard) {
              _webView?.runJavaScript(_keyboardBridgeScript);
            }
            _webView?.runJavaScript(_pageHealthScript);
          },
        ),
      );
  }

  /// Single entry point for showing this host's web UI. Reuses the WebView
  /// session when it is still valid and otherwise drives the pairing login.
  Future<void> _enterWorkspace({bool isRetry = false}) async {
    _autoBlurKeyboard = await _settings.autoBlurKeyboard();
    _ensureWebView();
    if (!mounted) return;
    setState(() {
      _auth = _WorkspaceAuth.checking;
      _failure = null;
      if (!isRetry) _webRetries = 0;
    });

    final origin = 'http://127.0.0.1:${_host.localPort}';

    // A server upgrade ships a new front-end bundle under a new asset hash.
    // Detect a changed build and drop the cached web front end (cookies and
    // localStorage are kept) so the view never runs a stale bundle against
    // the new API.
    await _syncFrontendBuild(origin);

    final target = await _restoreTarget();
    _target = target;

    final cookie = await const WebData().sessionCookie(_host.localPort);
    if (cookie != null && await _cookieStillValid(origin, cookie)) {
      // A saved session page may have been deleted on the server: fall back
      // to the UI root instead of showing an error page.
      _target = await _resolveTarget(origin, target);
      _auth = _WorkspaceAuth.verified;
      if (!mounted) return;
      setState(() {});
      await _webView!.loadRequest(Uri.parse(_target!));
      return;
    }

    // Not authenticated: get a one-time link and let opencode's own web UI
    // perform the login. The app never parses the auth response.
    String? link;
    try {
      link = await _session.connection.session?.createPairLink(origin);
    } catch (_) {}
    final pairUri = link == null ? null : Uri.tryParse(link);
    if (pairUri == null) {
      _fail(AppL10n.t.connectionNotReady);
      return;
    }
    _auth = _WorkspaceAuth.pairing;
    if (!mounted) return;
    setState(() {});
    await _webView!.loadRequest(pairUri);
  }

  /// Called when the WebView leaves the one-time pairing page: the login
  /// finished. The link is consumed at this point and must never be reused.
  Future<void> _completePairing(String? url) async {
    final uri = Uri.tryParse(url ?? '');
    if (uri == null || uri.path.startsWith('/auth/connect')) return;
    _auth = _WorkspaceAuth.verified;
    if (!mounted) return;
    setState(() {});
    final origin = 'http://127.0.0.1:${_host.localPort}';
    final target = _target == null
        ? null
        : await _resolveTarget(origin, _target!);
    _target = target;
    _webRetries = 0;
    _pageState = 'rendered';
    if (target != null && url != target) {
      await _webView?.loadRequest(Uri.parse(target));
    }
  }

  /// The saved page may be gone (session deleted on the server). Probe it
  /// first and fall back to the UI root on 404.
  Future<String> _resolveTarget(String origin, String target) async {
    if (target == origin || target == '$origin/') return '$origin/';
    final exists = await _targetExists(target);
    if (exists) return target;
    _savedUrl = '$origin/';
    unawaited(_stateStore.saveUrl(_host.id, '$origin/'));
    return '$origin/';
  }

  Future<bool> _targetExists(String url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client.getUrl(Uri.parse(url));
      final cookie = await const WebData().sessionCookie(_host.localPort);
      if (cookie != null) {
        request.headers.set(
          HttpHeaders.cookieHeader,
          '${cookie.key}=${cookie.value}',
        );
      }
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      await response.drain<void>();
      return response.statusCode != 404;
    } catch (_) {
      // Network hiccups are not 404s; keep the saved page.
      return true;
    } finally {
      client.close(force: true);
    }
  }

  /// A web-page failure (bad load, or an already-used pairing link) is
  /// handled with one action: run the entry flow again once. The entry flow
  /// re-checks the front-end build, the session cookie and pairs if needed.
  void _onPageHealth(String raw) {
    if (raw.isEmpty) return;
    var state = raw;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['state'] is String) {
        state = decoded['state'] as String;
      }
    } catch (_) {}
    if (state == 'ok') {
      _pageState = 'rendered';
      _webRetries = 0;
      return;
    }
    if (state == 'unauthorized') {
      _pageState = 'unauthorized';
      _logEvent('health:unauthorized (session expired)');
      unawaited(_webFailed('session expired'));
      return;
    }
    if (state != 'pairerror') return;
    _pageState = 'pairerror';
    _logEvent('health:pairerror');
    unawaited(_webFailed('pair link rejected'));
  }

  /// Exactly one automatic re-run of the entry flow. A single-use pairing
  /// link or a stale page both resolve by doing this again; a second failure
  /// stops and shows the error page.
  Future<void> _webFailed(String reason) async {
    if (!mounted || _webRetrying) return;
    if (_webRetries >= 1) {
      _fail(AppL10n.t.pageLoadFailed);
      return;
    }
    _webRetrying = true;
    _webRetries += 1;
    _logEvent('web failure ($reason), reloading host');
    try {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (!mounted) return;
      await _reloadHost(isRetry: true);
    } finally {
      _webRetrying = false;
    }
  }

  /// Clear the web cache and run the entry flow again. Used by the single
  /// automatic retry and by the toolbar's refresh button. Cookies and
  /// localStorage are preserved, so the login survives.
  Future<void> _reloadHost({bool isRetry = false}) async {
    await const WebData().clearWebCache();
    if (!mounted) return;
    await _enterWorkspace(isRetry: isRetry);
  }

  /// Manual refresh (toolbar and the error page's retry button).
  Future<void> reloadHost() async {
    _webRetries = 0;
    await _reloadHost();
  }

  Future<({bool healthy, String? build})> _probeService(String origin) async {
    final build = await _fetchFrontendBuild(origin);
    return (healthy: build != null, build: build);
  }

  void _logEvent(String event) {
    final now = DateTime.now();
    final ts =
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}';
    final tag = '${_host.name}#${_host.localPort}';
    _events.add('$ts [$tag] $event');
    if (_events.length > 30) _events.removeAt(0);
    debugPrint('OC recover $ts [$tag] $event');
  }

  Future<void> _showDiagnostics() async {
    final origin = 'http://127.0.0.1:${_host.localPort}';
    final probe = await _probeService(origin);
    final stored = await _stateStore.loadFrontendBuild(_host.id);
    final version = await _fetchServerVersion(origin);
    final lines = <String>[
      '${AppL10n.t.diagHost}: ${_host.name} (${_host.id})',
      '${AppL10n.t.diagOrigin}: $origin',
      '${AppL10n.t.diagVersion}: ${version ?? '?'}',
      '${AppL10n.t.diagBuild}: server=${probe.build ?? '?'} '
          'stored=${stored ?? '?'}',
      '${AppL10n.t.diagState}: $_pageState, auth=${_auth.name}',
      '',
      AppL10n.t.diagEvents,
      ...(_events.isEmpty ? const <String>['-'] : _events),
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

  Future<String?> _fetchServerVersion(String origin) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client.getUrl(Uri.parse('$origin/api/info'));
      final cookie = await const WebData().sessionCookie(_host.localPort);
      if (cookie != null) {
        request.headers.set(
          HttpHeaders.cookieHeader,
          '${cookie.key}=${cookie.value}',
        );
      }
      final response = await request.close().timeout(
        const Duration(seconds: 6),
      );
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode != 200) return null;
      final data = jsonDecode(body);
      if (data is Map && data['version'] is String) {
        return data['version'] as String;
      }
    } catch (_) {
    } finally {
      client.close(force: true);
    }
    return null;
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
      final match = RegExp(r'/_assets/index-([A-Za-z0-9_-]+)\.js')
          .firstMatch(body);
      return match?.group(1);
    } catch (_) {
      // Network hiccups should not block entering the workspace.
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> _cookieStillValid(
    String origin,
    MapEntry<String, String> cookie,
  ) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client.getUrl(Uri.parse('$origin/api/session'));
      request.headers.set(
        HttpHeaders.cookieHeader,
        '${cookie.key}=${cookie.value}',
      );
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      await response.drain<void>();
      return response.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  @override
  void dispose() {
    _saveUrlDebounce?.cancel();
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
    final webView = _webView;
    if (webView == null) return false;
    // Back is app-level, not browser-history-based: a session detail view
    // returns to the session list, and from the list (or any other web UI
    // page) we leave the workspace back to the host list.
    final current = Uri.tryParse(_currentUrl ?? '');
    final inSession =
        current != null && current.pathSegments.contains('session');
    if (inSession) {
      final origin = current.replace(path: '/', query: '', fragment: '');
      _currentUrl = origin.toString();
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
    final webView = _webView;
    if (webView == null || _cyclingSession) return;
    _cyclingSession = true;
    try {
      final before = _currentUrl;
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
      if (!mounted || _currentUrl != before) return;
      final next = nextVisitedSession(
        _visitedSessions,
        sessionIdFromRoute(before),
      );
      final base = serverBase(before);
      if (next == null || base == null) return;
      await webView.loadRequest(Uri.parse('$base/session/$next'));
    } finally {
      _cyclingSession = false;
    }
  }

  void _rememberVisitedSession(String? url) {
    final id = sessionIdFromRoute(url);
    if (id == null) return;
    _visitedSessions.remove(id);
    _visitedSessions.add(id);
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

  @override
  Widget build(BuildContext context) {
    final snapshot = _session.connection.state;
    if (snapshot.phase == ConnectionPhase.failed) {
      return _ErrorBody(
        message: snapshot.message ?? AppL10n.t.connectionFailedTitle,
        onRetry: () => unawaited(widget.manager.retry(_host.id)),
        onDiagnostics: () => unawaited(_showDiagnostics()),
      );
    }
    if (_auth == _WorkspaceAuth.failed) {
      return _ErrorBody(
        message: _failure ?? AppL10n.t.pageLoadFailed,
        onRetry: () => unawaited(reloadHost()),
        onDiagnostics: () => unawaited(_showDiagnostics()),
      );
    }
    final webView = _webView;
    if (webView != null) {
      return Stack(
        children: [
          WebViewWidget(controller: webView),
          if (_auth == _WorkspaceAuth.checking)
            const Positioned.fill(
              child: ColoredBox(
                color: Color(0x00000000),
                child: Center(child: CircularProgressIndicator()),
              ),
            ),
        ],
      );
    }
    return ConnectView(snapshot: snapshot);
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
