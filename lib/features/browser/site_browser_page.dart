import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/app_language.dart';
import '../../core/connection_controller.dart';
import '../../core/connection_state.dart';
import '../../data/browser_session.dart';
import '../../data/browser_sync.dart';
import '../../data/site_store.dart';
import '../../session/browser_controller.dart';
import '../../ssh/tunnel_session.dart';
import '../workspace/floating_window_header.dart';

/// Closes a site's local forward listener.
typedef ForwardCloser = Future<void> Function();

/// Opens the local forward for [site] through [tunnel] and returns its closer.
typedef SiteForwardOpener = Future<ForwardCloser> Function(
  TunnelSession tunnel,
  SiteEntry site,
);

/// Chrome-style browser for the host's intranet sites.
///
/// Sites are plain `host:port` forwards through the SSH tunnel: each tab's
/// WebView loads `http://127.0.0.1:<localPort>` and all traffic leaves the
/// machine from the server. The navigation page lists the saved sites and
/// acts as the new-tab page.
class SiteBrowserPage extends StatefulWidget {
  const SiteBrowserPage({
    super.key,
    required this.hostName,
    required this.store,
    required this.tunnel,
    this.isLocal = false,
    this.connection,
    this.onReconnect,
    this.openForward,
    this.browserController,
  });

  final String hostName;
  final SiteStore store;

  /// The host's current tunnel, or null while it is not connected. Resolved
  /// per operation so an automatic reconnect never leaves a tab forwarding
  /// through a dead session.
  final TunnelSession? Function() tunnel;

  /// 本机 does not need a tunnel: sites open directly from this machine.
  final bool isLocal;

  /// The host's connection so the page can wait for a reconnect to settle and
  /// show its failure message. Null on 本机 or when reconnect is unavailable.
  final ConnectionController? connection;

  /// Starts a fresh connection attempt (the manager's retry) when a refresh
  /// or retry finds the link down.
  final Future<void> Function()? onReconnect;

  /// Opens the forwards; defaults to [SshTunnelSession.openSiteForward].
  /// Overridable so tests can run without a real SSH tunnel.
  final SiteForwardOpener? openForward;

  /// Floating-window state; the page registers a back handler so a system
  /// back closes the compact address editor before the window minimizes.
  final BrowserController? browserController;

  @override
  State<SiteBrowserPage> createState() => _SiteBrowserPageState();
}

/// One open browser tab: a site plus its own WebView controller.
class _BrowserTab {
  _BrowserTab(this.id, this.site);

  final String id;
  SiteEntry site;

  /// Created on first open; null while the platform view is not available.
  WebViewController? controller;
  String address = '';
  String? error;

  /// True while the page is waiting for the tunnel to come back.
  bool reconnecting = false;

  /// Whether the WebView has forward history; refreshed on every URL change.
  bool canGoForward = false;
}

/// A load failure whose message is shown as-is (no `Bad state:` prefix).
class _BrowserLoadError implements Exception {
  const _BrowserLoadError(this.message);

  final String message;

  @override
  String toString() => message;
}

class _SiteBrowserPageState extends State<SiteBrowserPage> {
  List<SiteEntry> _sites = const [];
  bool _loaded = false;
  bool _home = true;

  /// The user pressed ＋ (or the nav page's ＋) and the next site picked from
  /// the navigation page must open in a brand-new tab, even when that site
  /// already has a tab.
  bool _newTabPending = false;
  final List<_BrowserTab> _tabs = [];
  late final BrowserSessionStore _sessionStore = BrowserSessionStore(
    hostId: widget.store.hostId,
  );
  BrowserSessionState _session = BrowserSessionState.empty;
  Timer? _syncTimer;
  bool _restoring = false;
  int _active = -1;

  /// Narrow-screen mode: the address bar shows a button that swaps the top
  /// row for a full-width editor until submitted or dismissed.
  bool _addressEditing = false;

  /// Live forwards by site id, all opened on [_forwardsTunnel].
  final Map<String, ForwardCloser> _forwards = {};
  TunnelSession? _forwardsTunnel;

  /// Serializes forward mutations so a reconnect racing with a manual
  /// refresh never binds the same local port twice.
  Future<void> _forwardOps = Future<void>.value();

  /// Shared in-flight reconnect attempt (concurrent retries await it).
  Future<void>? _reconnecting;

  /// Last known readiness of [SiteBrowserPage.connection]; a transition to
  /// ready means a fresh tunnel came up.
  bool _wasReady = false;

  final TextEditingController _omnibox = TextEditingController();
  final FocusNode _omniboxFocus = FocusNode(debugLabel: 'browser omnibox');

  @override
  void initState() {
    super.initState();
    _attachConnection(widget.connection);
    widget.browserController?.attachBackHandler(_handleBackIfEditing);
    _syncTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(_syncNow()),
    );
    unawaited(_boot());
  }

  @override
  void didUpdateWidget(covariant SiteBrowserPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.connection, widget.connection)) {
      oldWidget.connection?.removeListener(_onConnectionChanged);
      _attachConnection(widget.connection);
    }
    if (!identical(oldWidget.browserController, widget.browserController)) {
      oldWidget.browserController?.attachBackHandler(null);
      widget.browserController?.attachBackHandler(_handleBackIfEditing);
    }
  }

  void _attachConnection(ConnectionController? connection) {
    if (connection == null) {
      _wasReady = false;
      return;
    }
    _wasReady = connection.state.phase == ConnectionPhase.ready;
    connection.addListener(_onConnectionChanged);
  }

  @override
  void dispose() {
    widget.connection?.removeListener(_onConnectionChanged);
    widget.browserController?.attachBackHandler(null);
    _syncTimer?.cancel();
    final closers = _forwards.values.toList();
    _forwards.clear();
    _forwardsTunnel = null;
    for (final close in closers) {
      unawaited(close());
    }
    _omnibox.dispose();
    _omniboxFocus.dispose();
    super.dispose();
  }

  /// A fresh tunnel came up (auto reconnect or foreground resume): rebind
  /// the forwards and retry the tabs that failed while offline.
  void _onConnectionChanged() {
    final connection = widget.connection;
    if (connection == null) return;
    final ready = connection.state.phase == ConnectionPhase.ready;
    final wasReady = _wasReady;
    _wasReady = ready;
    if (!ready || wasReady) return;
    final tunnel = widget.tunnel();
    if (tunnel == null) return;
    unawaited(_recoverOnTunnel(tunnel));
  }

  Future<void> _recoverOnTunnel(TunnelSession tunnel) async {
    if (widget.isLocal) return;
    await _serializeForwardOps(() async {
      if (!mounted) return;
      if (_forwardsTunnel != null && !identical(_forwardsTunnel, tunnel)) {
        await _dropForwardsLocked();
      }
      _forwardsTunnel = tunnel;
      final opener = widget.openForward ?? _defaultOpenForward;
      final seen = <String>{};
      for (final tab in [..._tabs]) {
        if (!mounted) return;
        if (!seen.add(tab.site.id)) continue;
        if (_forwards.containsKey(tab.site.id)) continue;
        try {
          final close = await opener(tunnel, tab.site);
          if (!mounted || !identical(_forwardsTunnel, tunnel)) {
            await close();
            continue;
          }
          _forwards[tab.site.id] = close;
        } catch (_) {
          // Leave it; the explicit refresh button will try again.
        }
      }
    });
    // Retry the tabs whose load failed while the link was down.
    for (final tab in [..._tabs]) {
      if (!mounted) return;
      if (tab.error != null && !tab.reconnecting) {
        await _loadTab(tab);
      }
    }
  }

  Future<void> _boot() async {
    final sites = await widget.store.load();
    final session = await _sessionStore.load();
    if (!mounted) return;
    setState(() {
      _sites = sites;
      _session = session;
      _loaded = true;
    });
    if (session.tabs.isNotEmpty) {
      await _restoreTabs(session);
    }
    unawaited(_syncNow());
  }

  /// Rebuilds the tabs recorded on the host / in the local cache.
  Future<void> _restoreTabs(BrowserSessionState state) async {
    _restoring = true;
    for (final tab in state.tabs) {
      SiteEntry? site;
      for (final entry in _sites) {
        if (entry.id == tab.siteId) {
          site = entry;
          break;
        }
      }
      if (site == null) continue;
      await _openSite(site, pathOverride: tab.path);
    }
    _restoring = false;
    if (!mounted) return;
    setState(() {
      _home = _tabs.isEmpty;
      if (_tabs.isNotEmpty) {
        _active = state.active.clamp(0, _tabs.length - 1);
      }
    });
    _syncOmniboxToActive();
    await _persistSession();
  }

  /// Pull-merge-push sites and the open-tab session with the host.
  Future<void> _syncNow() async {
    final tunnel = widget.tunnel();
    if (tunnel == null) return;
    try {
      final result = await BrowserSync(hostId: widget.store.hostId)
          .sync(tunnel, _session);
      if (!mounted) return;
      setState(() => _sites = result.sites);
      _session = result.session;
      if (result.sessionChanged &&
          _tabs.isEmpty &&
          result.session.tabs.isNotEmpty) {
        await _restoreTabs(result.session);
      }
    } catch (_) {}
  }

  /// Stores the open tabs locally and on the host.
  Future<void> _persistSession() async {
    if (_restoring) return;
    final state = BrowserSessionState(
      tabs: [
        for (final tab in _tabs)
          BrowserTabState(siteId: tab.site.id, path: _pathOf(tab)),
      ],
      active: _active,
      updatedAt: DateTime.now(),
    );
    _session = state;
    final tunnel = widget.tunnel();
    if (tunnel == null) {
      await _sessionStore.save(state);
      return;
    }
    try {
      await BrowserSync(hostId: widget.store.hostId).pushSession(tunnel, state);
    } catch (_) {
      await _sessionStore.save(state);
    }
  }

  String _pathOf(_BrowserTab tab) {
    final uri = Uri.tryParse(tab.address);
    if (uri == null) return '';
    if (uri.host == tab.site.targetHost && uri.port == tab.site.targetPort) {
      return _pathWithQuery(uri);
    }
    return _pathWithQuery(uri);
  }

  _BrowserTab? get _activeTab =>
      _active >= 0 && _active < _tabs.length ? _tabs[_active] : null;

  SiteEntry? _siteForTarget(Uri uri) {
    for (final site in _sites) {
      if (site.matchesTarget(uri)) return site;
    }
    return null;
  }

  Future<void> _reloadSites() async {
    final sites = await widget.store.load();
    if (!mounted) return;
    setState(() => _sites = sites);
  }

  Future<void> _openSite(
    SiteEntry site, {
    String? pathOverride,
    bool newTab = false,
  }) async {
    var entry = site;
    if (entry.localPort == null) {
      entry = await widget.store.upsert(entry);
      await _reloadSites();
    }

    // Reuse the existing tab for this site; a new request opens a new one
    // only when the site has no tab yet.
    final existing = _tabs.indexWhere((tab) => tab.site.id == entry.id);
    final forceNew = newTab || _newTabPending;
    _newTabPending = false;
    if (existing >= 0 && !forceNew) {
      setState(() {
        _active = existing;
        _home = false;
      });
    } else {
      setState(() {
        _tabs.add(_BrowserTab(newSiteId('b'), entry));
        _active = _tabs.length - 1;
        _home = false;
      });
    }
    await _loadTab(_activeTab!, pathOverride: pathOverride);
    unawaited(_persistSession());
  }

  /// Loads [tab]'s site (at [pathOverride] when given): reconnects the tunnel
  /// if it is down, rebinds a forward from an earlier session, then loads.
  Future<void> _loadTab(_BrowserTab tab, {String? pathOverride}) async {
    final entry = tab.site;
    final url = widget.isLocal
        ? entry.targetUri(pathOverride: pathOverride)
        : entry.localUri(pathOverride: pathOverride);
    tab.address = _displayAddress(entry, url);
    if (_activeTab?.id == tab.id) _syncOmnibox(tab);

    try {
      await _acquireForward(tab, entry);
      // Creating the platform controller can fail (no webview); that shows
      // the error view instead of crashing the page.
      tab.controller ??= _createController(() => tab);
      await tab.controller?.loadRequest(url);
    } catch (error) {
      if (mounted) {
        setState(() {
          tab.error = AppL10n.t.browserLoadFailed(error.toString());
        });
      }
    }
    if (mounted) setState(() {});
  }

  /// Opens (or keeps alive) the tunnel forward backing [entry]'s tab.
  Future<void> _acquireForward(_BrowserTab tab, SiteEntry entry) async {
    tab.error = null;
    if (widget.isLocal) return;
    final tunnel = await _ensureTunnel(tab);
    if (tunnel == null) {
      throw _BrowserLoadError(_connectionMessage());
    }
    await _serializeForwardOps(() async {
      // Forwards opened on an earlier session point at a dead client and keep
      // their local port bound: close them before binding it again.
      if (_forwardsTunnel != null && !identical(_forwardsTunnel, tunnel)) {
        await _dropForwardsLocked();
      }
      _forwardsTunnel = tunnel;
      if (_forwards.containsKey(entry.id)) return;
      final opener = widget.openForward ?? _defaultOpenForward;
      final close = await opener(tunnel, entry);
      if (!mounted || !identical(_forwardsTunnel, tunnel)) {
        try {
          await close();
        } catch (_) {}
        return;
      }
      _forwards[entry.id] = close;
    });
  }

  /// Runs forward mutations one at a time.
  Future<T> _serializeForwardOps<T>(Future<T> Function() action) {
    final result = _forwardOps.then((_) => action());
    _forwardOps = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<void> _dropForwardsLocked() async {
    final closers = _forwards.values.toList();
    _forwards.clear();
    _forwardsTunnel = null;
    for (final close in closers) {
      try {
        await close();
      } catch (_) {}
    }
  }

  Future<ForwardCloser> _defaultOpenForward(
    TunnelSession tunnel,
    SiteEntry site,
  ) async {
    if (tunnel is! SshTunnelSession) {
      throw _BrowserLoadError(AppL10n.t.tunnelFailed('forwarding unsupported'));
    }
    final forward = await tunnel.openSiteForward(
      remoteHost: site.targetHost,
      remotePort: site.targetPort,
      localPort: site.localPort!,
    );
    return forward.close;
  }

  /// Returns the live tunnel, attempting a reconnect when the link is down.
  /// [tab] shows the reconnecting state while the attempt is underway.
  Future<TunnelSession?> _ensureTunnel(_BrowserTab tab) async {
    final live = widget.tunnel();
    if (live != null) return live;
    final connection = widget.connection;
    final reconnect = widget.onReconnect;
    if (connection == null || reconnect == null) return null;

    final pending = _reconnecting;
    if (pending != null) {
      await pending;
      return widget.tunnel();
    }
    final attempt = _reconnect(connection, reconnect, tab);
    _reconnecting = attempt;
    try {
      await attempt;
    } finally {
      if (identical(_reconnecting, attempt)) _reconnecting = null;
    }
    return widget.tunnel();
  }

  Future<void> _reconnect(
    ConnectionController connection,
    Future<void> Function() reconnect,
    _BrowserTab tab,
  ) async {
    _setReconnecting(tab, true);
    try {
      // If a dial is already underway (startup, auto reconnect, foreground
      // resume), wait for that one instead of starting a second attempt.
      if (!_connectionBusy(connection)) {
        // A failed attempt blocks new dials for [ConnectionController.
        // retryCooldown]; wait it out so one refresh tap is enough. An
        // auto-reconnect attempt starting (or a live tunnel appearing)
        // during the wait ends it early.
        final cooldown = connection.retryCooldownRemaining;
        if (cooldown > Duration.zero) {
          await _waitCooldown(connection, cooldown);
        }
        if (!_connectionBusy(connection) && widget.tunnel() == null) {
          await reconnect();
        }
      }
      await _waitSettled(connection);
    } finally {
      _setReconnecting(tab, false);
    }
  }

  /// Waits out the retry cooldown unless a dial starts or the tunnel comes
  /// back sooner.
  Future<void> _waitCooldown(
    ConnectionController connection,
    Duration remaining,
  ) async {
    final done = Completer<void>();
    void listener() {
      if (widget.tunnel() != null || _connectionBusy(connection)) {
        if (!done.isCompleted) done.complete();
      }
    }

    connection.addListener(listener);
    final timer = Timer(remaining + const Duration(milliseconds: 50), () {
      if (!done.isCompleted) done.complete();
    });
    try {
      await done.future;
    } finally {
      timer.cancel();
      connection.removeListener(listener);
    }
  }

  static const _settleTimeout = Duration(seconds: 120);

  /// Waits until no dial/probe is in progress (or the safety timeout).
  Future<void> _waitSettled(ConnectionController connection) async {
    if (!_connectionBusy(connection)) return;
    final done = Completer<void>();
    void listener() {
      if (!_connectionBusy(connection) && !done.isCompleted) done.complete();
    }

    connection.addListener(listener);
    final timer = Timer(_settleTimeout, () {
      if (!done.isCompleted) done.complete();
    });
    try {
      await done.future;
    } finally {
      timer.cancel();
      connection.removeListener(listener);
    }
  }

  static bool _connectionBusy(ConnectionController connection) {
    if (connection.isConnecting) return true;
    return switch (connection.state.phase) {
      ConnectionPhase.authenticating ||
      ConnectionPhase.sshConnecting ||
      ConnectionPhase.tunneling ||
      ConnectionPhase.probing ||
      ConnectionPhase.startingServer => true,
      _ => false,
    };
  }

  String _connectionMessage() {
    final message = widget.connection?.state.message;
    if (message != null && message.trim().isNotEmpty) return message;
    return AppL10n.t.connectionNotReady;
  }

  void _setReconnecting(_BrowserTab tab, bool value) {
    if (!mounted || tab.reconnecting == value) return;
    setState(() => tab.reconnecting = value);
  }

  WebViewController _createController(_BrowserTab Function() tabOf) {
    return WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) =>
              _rewrite(tabOf().site, tabOf().id, request),
          onUrlChange: (change) {
            if (change.url == null) return;
            final tab = tabOf();
            tab.address = _displayAddress(tab.site, Uri.parse(change.url!));
            if (_activeTab?.id == tab.id) _syncOmnibox(tab);
            _refreshForwardState(tab);
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame == true && error.errorCode != -999) {
              final tab = tabOf();
              tab.error = AppL10n.t.browserLoadFailed(error.description);
              if (_activeTab?.id == tab.id && mounted) setState(() {});
            }
          },
        ),
      );
  }

  /// Redirects absolute links back to the tab's own intranet host into the
  /// local forward, and switches tunnels when the link points at another
  /// saved site.
  NavigationDecision _rewrite(
    SiteEntry site,
    String tabId,
    NavigationRequest request,
  ) {
    final uri = Uri.tryParse(request.url);
    if (uri == null) return NavigationDecision.navigate;
    final other = _siteForTarget(uri);
    if (other != null && other.id != site.id) {
      unawaited(_openSite(other, pathOverride: _pathWithQuery(uri)));
      return NavigationDecision.prevent;
    }
    if (site.matchesTarget(uri) && site.localPort != null) {
      final rewritten = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: site.localPort,
        path: uri.path,
        query: uri.query.isEmpty ? null : uri.query,
      );
      if (rewritten.toString() != request.url) {
        // 查找触发这次跳转的标签，用它的控制器重载。
        final index = _tabs.indexWhere((t) => t.site.id == site.id);
        if (index >= 0) {
          final controller = _tabs[index].controller;
          if (controller != null) {
            unawaited(controller.loadRequest(rewritten));
            return NavigationDecision.prevent;
          }
        }
        return NavigationDecision.navigate;
      }
    }
    return NavigationDecision.navigate;
  }

  String _pathWithQuery(Uri uri) =>
      '${uri.path}${uri.query.isEmpty ? '' : '?${uri.query}'}';

  String _displayAddress(SiteEntry site, Uri uri) {
    if (uri.host == '127.0.0.1' && uri.port == site.localPort) {
      return site.targetUri(pathOverride: _pathWithQuery(uri)).toString();
    }
    return uri.toString();
  }

  void _syncOmnibox(_BrowserTab tab) {
    // While the user is typing in the address bar, leave their text alone.
    if (_omniboxFocus.hasFocus || _addressEditing) return;
    _omnibox.text = tab.address;
  }

  /// Keeps the address bar mirroring the visible tab; the navigation page has
  /// no address, so it is cleared there.
  void _syncOmniboxToActive() {
    _omniboxFocus.unfocus();
    final text = _home ? '' : _activeTab?.address ?? '';
    if (_omnibox.text != text) _omnibox.text = text;
    if (_addressEditing) {
      _addressEditing = false;
      if (mounted) setState(() {});
    }
  }

  /// Asks the WebView whether it has forward history; the delegate does not
  /// report it, so refresh it whenever the URL changes.
  void _refreshForwardState(_BrowserTab tab) {
    final controller = tab.controller;
    if (controller == null) return;
    unawaited(
      controller
          .canGoForward()
          .then((value) {
            if (!mounted || tab.canGoForward == value) return;
            setState(() => tab.canGoForward = value);
          })
          .catchError((_) {}),
    );
  }

  Future<void> _addOrEditSite([SiteEntry? existing]) async {
    final draft = await showDialog<SiteEntry>(
      context: context,
      builder: (_) => _SiteDialog(existing: existing),
    );
    if (draft == null) return;
    final saved = await widget.store.upsert(draft);
    await _reloadSites();
    if (!mounted) return;
    unawaited(_syncNow());
    // 新增后直接开新标签，省一次点击；编辑保持当前标签。
    if (existing == null) {
      unawaited(_openSite(saved, newTab: true));
    } else {
      final index = _tabs.indexWhere((tab) => tab.site.id == saved.id);
      if (index >= 0) _tabs[index].site = saved;
      if (mounted) setState(() {});
    }
  }

  Future<void> _deleteSite(SiteEntry site) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(AppL10n.t.siteDeleteTitle),
        content: Text(AppL10n.t.siteDeleteBody(site.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(AppL10n.t.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(AppL10n.t.delete),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await widget.store.remove(site.id);
    await _reloadSites();
    // Close the site's tabs too.
    for (var i = _tabs.length - 1; i >= 0; i--) {
      if (_tabs[i].site.id == site.id) await _closeTab(i);
    }
    unawaited(_syncNow());
  }

  Future<void> _closeTab(int index) async {
    final tab = _tabs[index];
    if (!mounted) return;
    setState(() {
      _tabs.removeAt(index);
      if (_tabs.isEmpty) {
        _home = true;
        _active = -1;
      } else if (index < _active) {
        _active--;
      } else if (index == _active) {
        _active = (_active - 1).clamp(0, _tabs.length - 1);
      }
    });
    _syncOmniboxToActive();
    if (!_tabs.any((other) => other.site.id == tab.site.id)) {
      await _serializeForwardOps(() async {
        final close = _forwards.remove(tab.site.id);
        if (close != null) {
          try {
            await close();
          } catch (_) {}
        }
      });
    }
    unawaited(_persistSession());
  }

  /// ＋: the next site pick opens a fresh tab.
  void _newTab() {
    setState(() {
      _home = true;
      _newTabPending = true;
    });
    _syncOmniboxToActive();
  }

  /// Returning to the navigation page without creating a tab.
  void _goHome() {
    setState(() => _home = true);
    _syncOmniboxToActive();
  }

  /// Toolbar ⟳ and the error page's retry. When the link is down (or the
  /// forward belongs to an earlier tunnel) this reconnects first, rebinds the
  /// forward and reloads the tab's current URL.
  Future<void> _reload() async {
    final tab = _activeTab;
    if (tab == null) return;
    if (widget.isLocal) {
      if (tab.controller case final controller?) unawaited(controller.reload());
      return;
    }
    final tunnel = widget.tunnel();
    final fresh =
        tunnel != null &&
        identical(tunnel, _forwardsTunnel) &&
        _forwards.containsKey(tab.site.id);
    if (fresh && tab.error == null && !tab.reconnecting) {
      if (tab.controller case final controller?) unawaited(controller.reload());
      return;
    }
    await _openSite(tab.site, pathOverride: _pathOf(tab));
  }

  Future<void> _submitOmnibox(String value) async {
    final text = value.trim();
    if (text.isEmpty) return;
    _omniboxFocus.unfocus();
    final uri = Uri.tryParse(text.contains('://') ? text : 'http://$text');
    if (uri == null || uri.host.isEmpty) return;
    final site = _siteForTarget(uri);
    if (site != null) {
      await _openSite(
        site,
        pathOverride: _pathWithQuery(uri),
        newTab: _newTabPending || !_tabs.any((tab) => tab.site.id == site.id),
      );
      if (mounted) _syncOmniboxToActive();
      return;
    }
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(AppL10n.t.siteNotInList)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 500;
          return Column(
            children: [
              _topChrome(context, scheme, compact),
              Expanded(child: _content(context, compact)),
            ],
          );
        },
      ),
    );
  }

  /// Space kept clear at the left for the macOS traffic lights when the
  /// system title bar is merged into the surface.
  double get _macLeadingInset =>
      defaultTargetPlatform == TargetPlatform.macOS ? 88 : 0;

  /// Wide screens keep the original three rows (window header, tab strip,
  /// address row); phones fold all three into one toolbar row.
  Widget _topChrome(BuildContext context, ColorScheme scheme, bool compact) {
    if (compact) return _compactBar(context, scheme);
    return Column(
      children: [
        FloatingWindowHeader(
          leadingInset: _macLeadingInset,
          leadingIcon: Icons.public,
          title: '${AppL10n.t.browserTitle} · ${widget.hostName}',
        ),
        if (_tabs.isNotEmpty) _tabStrip(context),
        _omniboxRow(context, scheme),
      ],
    );
  }

  /// Tab strip styled like the session page's host tabs: chips with
  /// dividers, active chip highlighted, ＋ trailing.
  Widget _tabStrip(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    bool active(int index) => index == _active && !_home;
    return Container(
      key: const ValueKey('browser-tab-strip'),
      width: double.infinity,
      height: 44,
      color: scheme.surface,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (var i = 0; i < _tabs.length; i++) ...[
              if (i > 0 && !active(i - 1) && !active(i))
                Container(width: 1, height: 18, color: scheme.outlineVariant),
              _BrowserTabChip(
                label: _tabs[i].site.name,
                active: active(i),
                onTap: () => _selectTab(i),
                onClose: () => unawaited(_closeTab(i)),
              ),
            ],
            _NewTabChip(
              key: const ValueKey('browser-new-tab'),
              onOpen: _newTab,
            ),
          ],
        ),
      ),
    );
  }

  /// Chrome-style toolbar for wide windows: ← → ⟳ on the left, a rounded
  /// address pill to their right.
  Widget _omniboxRow(BuildContext context, ColorScheme scheme) {
    final tab = _activeTab;
    return Container(
      key: const ValueKey('browser-toolbar'),
      height: 44,
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(
          bottom: BorderSide(color: scheme.outlineVariant, width: 0.5),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Row(
        children: [
          _navButton(
            scheme,
            key: const ValueKey('browser-back'),
            icon: Icons.arrow_back,
            size: 36,
            onPressed: _backAction(tab),
          ),
          _navButton(
            scheme,
            key: const ValueKey('browser-forward'),
            icon: Icons.arrow_forward,
            size: 36,
            onPressed: _forwardAction(tab),
          ),
          _navButton(
            scheme,
            key: const ValueKey('browser-reload'),
            icon: Icons.refresh,
            size: 36,
            onPressed: tab == null ? null : () => unawaited(_reload()),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Container(
              height: 34,
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(17),
              ),
              child: TextField(
                controller: _omnibox,
                focusNode: _omniboxFocus,
                style: const TextStyle(fontSize: 13),
                textAlignVertical: TextAlignVertical.center,
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  // Room on both sides so long URLs do not run into the
                  // pill's rounded edges.
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                  hintText: AppL10n.t.browserOmniboxHint,
                  hintStyle: TextStyle(
                    fontSize: 13,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                onTapOutside: (_) => _omniboxFocus.unfocus(),
                textInputAction: TextInputAction.go,
                onSubmitted: (value) => unawaited(_submitOmnibox(value)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  VoidCallback? _backAction(_BrowserTab? tab) {
    if (tab == null) return null;
    final controller = tab.controller;
    return () async {
      if (controller != null && await controller.canGoBack()) {
        unawaited(controller.goBack());
      } else {
        _goHome();
      }
    };
  }

  VoidCallback? _forwardAction(_BrowserTab? tab) {
    if (tab == null || !tab.canGoForward) return null;
    final controller = tab.controller;
    return () async {
      if (controller != null && await controller.canGoForward()) {
        unawaited(controller.goForward());
      }
    };
  }

  /// Phones get one 44px row instead of the header, tab strip and address
  /// row: ← → ⟳ [Address bar] [tabs]. Tapping the address button swaps the
  /// row for a full-width editor; × cancels it.
  Widget _compactBar(BuildContext context, ColorScheme scheme) {
    return Container(
      key: const ValueKey('browser-toolbar'),
      height: 44,
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(
          bottom: BorderSide(color: scheme.outlineVariant, width: 0.5),
        ),
      ),
      padding: EdgeInsets.only(left: _macLeadingInset + 4, right: 4),
      child: _addressEditing
          ? _compactAddressEditor(context, scheme)
          : _compactAddressRow(context, scheme),
    );
  }

  Widget _compactAddressRow(BuildContext context, ColorScheme scheme) {
    final tab = _activeTab;
    return Row(
      children: [
        _navButton(
          scheme,
          key: const ValueKey('browser-back'),
          icon: Icons.arrow_back,
          size: 30,
          onPressed: _backAction(tab),
        ),
        _navButton(
          scheme,
          key: const ValueKey('browser-forward'),
          icon: Icons.arrow_forward,
          size: 30,
          onPressed: _forwardAction(tab),
        ),
        _navButton(
          scheme,
          key: const ValueKey('browser-reload'),
          icon: Icons.refresh,
          size: 30,
          onPressed: tab == null ? null : () => unawaited(_reload()),
        ),
        const SizedBox(width: 2),
        Expanded(
          child: Semantics(
            button: true,
            label: AppL10n.t.browserAddressBar,
            child: Material(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(17),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('browser-address-button'),
                onTap: _openAddressEditor,
                child: SizedBox(
                  height: 34,
                  child: Center(
                    child: Text(
                      AppL10n.t.browserAddressBar,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 2),
        _compactTabButton(scheme, 30),
      ],
    );
  }

  Widget _compactAddressEditor(BuildContext context, ColorScheme scheme) {
    return Row(
      children: [
        Expanded(
          child: Container(
            height: 34,
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(17),
            ),
            child: TextField(
              controller: _omnibox,
              focusNode: _omniboxFocus,
              style: const TextStyle(fontSize: 13),
              textAlignVertical: TextAlignVertical.center,
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                hintText: AppL10n.t.browserOmniboxHint,
                hintStyle: TextStyle(
                  fontSize: 13,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              onTapOutside: (_) => _closeAddressEditor(),
              textInputAction: TextInputAction.go,
              onSubmitted: (value) => unawaited(_submitOmnibox(value)),
            ),
          ),
        ),
        const SizedBox(width: 2),
        _navButton(
          scheme,
          key: const ValueKey('browser-address-close'),
          icon: Icons.close,
          size: 30,
          tooltip: AppL10n.t.browserAddressClose,
          onPressed: _closeAddressEditor,
        ),
      ],
    );
  }

  Widget _compactTabButton(ColorScheme scheme, double size) {
    return Semantics(
      button: true,
      label: AppL10n.t.browserTabsTitle,
      child: InkWell(
        key: const ValueKey('browser-tab-menu'),
        borderRadius: BorderRadius.circular(size / 2),
        onTap: () => unawaited(_showTabsSheet()),
        child: SizedBox(
          width: size,
          height: size,
          child: Stack(
            alignment: Alignment.center,
            clipBehavior: Clip.none,
            children: [
              Icon(
                Icons.tab_unselected,
                size: 18,
                color: scheme.onSurfaceVariant,
              ),
              if (_tabs.isNotEmpty)
                Positioned(
                  right: 0,
                  top: 0,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 3,
                      vertical: 1,
                    ),
                    constraints: const BoxConstraints(
                      minWidth: 13,
                      minHeight: 13,
                    ),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: scheme.primary,
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: Text(
                      _tabs.length > 9 ? '9+' : '${_tabs.length}',
                      style: TextStyle(
                        fontSize: 9,
                        height: 1,
                        fontWeight: FontWeight.w600,
                        color: scheme.onPrimary,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _openAddressEditor() {
    if (_addressEditing) return;
    final address = _home ? '' : (_activeTab?.address ?? '');
    _omnibox.value = TextEditingValue(
      text: address,
      selection: TextSelection.collapsed(offset: address.length),
    );
    setState(() => _addressEditing = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_addressEditing) return;
      _omniboxFocus.requestFocus();
      if (_omnibox.text.isNotEmpty) {
        _omnibox.selection = TextSelection(
          baseOffset: 0,
          extentOffset: _omnibox.text.length,
        );
      }
    });
  }

  void _closeAddressEditor() {
    if (!_addressEditing) return;
    _syncOmniboxToActive();
  }

  bool _handleBackIfEditing() {
    if (!_addressEditing) return false;
    _closeAddressEditor();
    return true;
  }

  void _selectTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    setState(() {
      _active = index;
      _home = false;
      _newTabPending = false;
    });
    _syncOmniboxToActive();
    unawaited(_persistSession());
  }

  /// Narrow-screen tab switcher: opens a bottom sheet listing the tabs with
  /// close buttons plus the new-tab entry that the wide tab strip shows.
  Future<void> _showTabsSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            final scheme = Theme.of(context).colorScheme;
            return SafeArea(
              top: false,
              child: Column(
                key: const ValueKey('browser-tabs-sheet'),
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                    child: Row(
                      children: [
                        Text(
                          AppL10n.t.browserTabsTitle,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ],
                    ),
                  ),
                  ListTile(
                    key: const ValueKey('browser-sheet-new-tab'),
                    leading: const Icon(Icons.add),
                    title: Text(AppL10n.t.newTab),
                    onTap: () {
                      Navigator.of(sheetContext).pop();
                      _newTab();
                    },
                  ),
                  const Divider(height: 1),
                  if (_tabs.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Text(
                        AppL10n.t.browserNoTabs,
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                    )
                  else
                    Flexible(
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          for (var i = 0; i < _tabs.length; i++)
                            ListTile(
                              key: ValueKey('browser-sheet-tab-$i'),
                              selected: i == _active && !_home,
                              leading: Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: i == _active && !_home
                                      ? scheme.primary
                                      : scheme.outlineVariant,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              title: Text(
                                _tabs[i].site.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              trailing: IconButton(
                                key: ValueKey('browser-sheet-close-$i'),
                                icon: const Icon(Icons.close, size: 18),
                                tooltip: AppL10n.t.close,
                                onPressed: () async {
                                  await _closeTab(i);
                                  if (sheetContext.mounted) {
                                    setSheetState(() {});
                                  }
                                },
                              ),
                              onTap: () {
                                _selectTab(i);
                                Navigator.of(sheetContext).pop();
                              },
                            ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 8),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _navButton(
    ColorScheme scheme, {
    required Key key,
    required IconData icon,
    required double size,
    required VoidCallback? onPressed,
    String tooltip = '',
  }) {
    return IconButton(
      key: key,
      onPressed: onPressed,
      icon: Icon(icon),
      tooltip: tooltip.isEmpty ? null : tooltip,
      style: IconButton.styleFrom(
        foregroundColor: scheme.onSurfaceVariant,
        disabledForegroundColor: scheme.onSurfaceVariant.withValues(
          alpha: 0.38,
        ),
        iconSize: size <= 30 ? 18 : 20,
        padding: EdgeInsets.zero,
        minimumSize: Size.square(size),
        fixedSize: Size.square(size),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
  }

  Widget _content(BuildContext context, bool compact) {
    if (!_loaded) return const Center(child: CircularProgressIndicator());
    if (_home || _activeTab == null) {
      return _siteList(context, compact);
    }
    final tab = _activeTab!;
    if (tab.reconnecting) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(height: 10),
            Text(AppL10n.t.reconnecting),
          ],
        ),
      );
    }
    if (tab.error != null) {
      return _errorView(context, tab, tab.error!);
    }
    final controller = tab.controller;
    if (controller == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return WebViewWidget(controller: controller);
  }

  Widget _errorView(BuildContext context, _BrowserTab tab, String message) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: () => unawaited(_reload()),
            icon: const Icon(Icons.refresh),
            label: Text(AppL10n.t.refresh),
          ),
        ],
      ),
    );
  }

  Widget _siteList(BuildContext context, bool compact) {
    final list = _sites.isEmpty
        ? Center(child: Text(AppL10n.t.sitesEmpty))
        : ListView(
            children: [
              for (final site in _sites)
                ListTile(
                  key: ValueKey('browser-site-${site.id}'),
                  leading: Icon(
                    site.scheme == 'https' ? Icons.lock_outline : Icons.link,
                    size: 20,
                  ),
                  title: Text(
                    site.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${site.scheme}://${site.targetHost}:${site.targetPort}${site.path}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () =>
                      unawaited(_openSite(site, newTab: _newTabPending)),
                  trailing: PopupMenuButton<String>(
                    tooltip: '',
                    onSelected: (value) {
                      if (value == 'edit') {
                        unawaited(_addOrEditSite(site));
                      }
                      if (value == 'delete') {
                        unawaited(_deleteSite(site));
                      }
                    },
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: 'edit',
                        child: Text(AppL10n.t.siteEditTitle),
                      ),
                      PopupMenuItem(
                        value: 'delete',
                        child: Text(AppL10n.t.delete),
                      ),
                    ],
                  ),
                ),
            ],
          );
    // Phones drop the extra "Browser +" title row so the site list sits
    // directly under the single toolbar row; "+" becomes a floating button.
    if (compact) {
      return Stack(
        children: [
          Positioned.fill(child: list),
          Positioned(
            right: 16,
            bottom: 16,
            child: FloatingActionButton(
              key: const ValueKey('browser-add-site'),
              onPressed: () => unawaited(_addOrEditSite()),
              tooltip: AppL10n.t.siteNewTitle,
              child: const Icon(Icons.add),
            ),
          ),
        ],
      );
    }
    return Column(
      children: [
        SizedBox(
          height: 48,
          child: Row(
            children: [
              const SizedBox(width: 12),
              Text(
                AppL10n.t.browserTitle,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const Spacer(),
              IconButton(
                key: const ValueKey('browser-add-site'),
                onPressed: () => unawaited(_addOrEditSite()),
                icon: const Icon(Icons.add),
                tooltip: AppL10n.t.siteNewTitle,
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(child: list),
      ],
    );
  }
}

class _SiteDialog extends StatefulWidget {
  const _SiteDialog({this.existing});

  final SiteEntry? existing;

  @override
  State<_SiteDialog> createState() => _SiteDialogState();
}

class _SiteDialogState extends State<_SiteDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.existing?.name ?? '',
  );
  late final TextEditingController _url = TextEditingController(
    text: widget.existing == null
        ? ''
        : widget.existing!.targetUri().toString(),
  );
  String? _error;

  @override
  void initState() {
    super.initState();
    _url.addListener(() {
      final https = _parse(_url.text)?.scheme == 'https';
      if (https != _isHttps()) setState(() {});
    });
  }

  bool _isHttps() => _parse(_url.text)?.scheme == 'https';

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    super.dispose();
  }

  /// Accepts full URLs and bare `host:port` (defaults to http).
  Uri? _parse(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    final uri = Uri.tryParse(text.contains('://') ? text : 'http://$text');
    if (uri == null || uri.host.isEmpty) return null;
    return uri;
  }

  void _submit() {
    final uri = _parse(_url.text);
    if (uri == null) {
      setState(() => _error = AppL10n.t.siteUrlInvalid);
      return;
    }
    final port = uri.port != 0 ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    final name = _name.text.trim().isEmpty
        ? '${uri.host}:$port'
        : _name.text.trim();
    Navigator.pop(
      context,
      SiteEntry(
        id: widget.existing?.id ?? newSiteId('s'),
        name: name,
        scheme: uri.scheme,
        targetHost: uri.host,
        targetPort: port,
        path: uri.path,
        localPort: widget.existing?.localPort,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        widget.existing == null
            ? AppL10n.t.siteNewTitle
            : AppL10n.t.siteEditTitle,
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _url,
              autofocus: widget.existing == null,
              decoration: InputDecoration(
                labelText: AppL10n.t.siteAddress,
                hintText: 'http://192.168.1.10:3000/app',
                errorText: _error,
              ),
              textInputAction: TextInputAction.next,
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _name,
              decoration: InputDecoration(
                labelText: '${AppL10n.t.siteName}（可选）',
              ),
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
            ),
            if (_isHttps())
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  AppL10n.t.siteHttpsWarning,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(AppL10n.t.cancel),
        ),
        FilledButton(onPressed: _submit, child: Text(AppL10n.t.siteAdd)),
      ],
    );
  }
}

/// Browser tab chip mirroring the workspace host tab: leading dot, title,
/// inline close button.
class _BrowserTabChip extends StatelessWidget {
  const _BrowserTabChip({
    required this.label,
    required this.active,
    required this.onTap,
    required this.onClose,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final foreground = active ? scheme.onSurface : scheme.onSurfaceVariant;
    return Semantics(
      button: true,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: 34,
          padding: const EdgeInsets.only(left: 10, right: 2),
          decoration: active
              ? BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(6),
                )
              : null,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: active ? scheme.primary : scheme.outlineVariant,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 150),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: foreground,
                    fontSize: 13,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
              const SizedBox(width: 2),
              Semantics(
                button: true,
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: onClose,
                  child: SizedBox(
                    width: 24,
                    height: 24,
                    child: Icon(
                      Icons.close,
                      size: 14,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The ＋ chip that opens the navigation (new-tab) page.
class _NewTabChip extends StatelessWidget {
  const _NewTabChip({super.key, required this.onOpen});

  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onOpen,
        child: SizedBox(
          width: 34,
          height: 34,
          child: Icon(Icons.add, size: 18, color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }
}
