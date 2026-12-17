import 'dart:async';

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/app_language.dart';
import '../../data/browser_session.dart';
import '../../data/browser_sync.dart';
import '../../data/site_store.dart';
import '../../ssh/port_forward.dart';
import '../../ssh/tunnel_session.dart';
import '../workspace/floating_window_header.dart';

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
  });

  final String hostName;
  final SiteStore store;

  /// The host's current tunnel, or null while it is not connected. Resolved
  /// per operation so an automatic reconnect never leaves a tab forwarding
  /// through a dead session.
  final TunnelSession? Function() tunnel;

  /// 本机 does not need a tunnel: sites open directly from this machine.
  final bool isLocal;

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

  /// Whether the WebView has forward history; refreshed on every URL change.
  bool canGoForward = false;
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

  final Map<String, LocalForward> _forwards = {};
  final Map<String, int> _forwardRefs = {};

  final TextEditingController _omnibox = TextEditingController();
  final FocusNode _omniboxFocus = FocusNode(debugLabel: 'browser omnibox');

  @override
  void initState() {
    super.initState();
    _syncTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(_syncNow()),
    );
    unawaited(_boot());
  }

  @override
  void dispose() {
    _syncTimer?.cancel();
    for (final forward in _forwards.values) {
      unawaited(forward.close());
    }
    _forwards.clear();
    _forwardRefs.clear();
    _omnibox.dispose();
    _omniboxFocus.dispose();
    super.dispose();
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
    final tab = _activeTab!;
    final url = widget.isLocal
        ? entry.targetUri(pathOverride: pathOverride)
        : entry.localUri(pathOverride: pathOverride);
    tab.address = _displayAddress(entry, url);
    _syncOmnibox(tab);

    try {
      // Creating the platform controller can fail (no webview); that shows
      // the error view instead of crashing the page.
      tab.controller ??= _createController(() => tab);
      await _acquireForward(tab, entry);
      await tab.controller?.loadRequest(url);
    } catch (error) {
      if (mounted) {
        setState(() {
          tab.error = AppL10n.t.browserLoadFailed(error.toString());
        });
      }
    }
    unawaited(_persistSession());
  }

  /// Opens (or keeps alive) the tunnel forward backing [entry]'s tab.
  Future<void> _acquireForward(_BrowserTab tab, SiteEntry entry) async {
    tab.error = null;
    if (widget.isLocal) return;
    final tunnel = widget.tunnel();
    if (tunnel == null) {
      throw StateError(AppL10n.t.connectionNotReady);
    }
    if (tunnel is! SshTunnelSession) {
      throw StateError(AppL10n.t.tunnelFailed('forwarding unsupported'));
    }
    final refs = _forwardRefs[entry.id] ?? 0;
    if (refs > 0 && _forwards.containsKey(entry.id)) {
      _forwardRefs[entry.id] = refs + 1;
      return;
    }
    final forward = await tunnel.openSiteForward(
      remoteHost: entry.targetHost,
      remotePort: entry.targetPort,
      localPort: entry.localPort!,
    );
    _forwards[entry.id] = forward;
    _forwardRefs[entry.id] = 1;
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
    if (_omniboxFocus.hasFocus) return;
    _omnibox.text = tab.address;
  }

  /// Keeps the address bar mirroring the visible tab; the navigation page has
  /// no address, so it is cleared there.
  void _syncOmniboxToActive() {
    _omniboxFocus.unfocus();
    final text = _home ? '' : _activeTab?.address ?? '';
    if (_omnibox.text != text) _omnibox.text = text;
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
    final refs = _forwardRefs[tab.site.id] ?? 0;
    if (refs > 1) {
      _forwardRefs[tab.site.id] = refs - 1;
    } else {
      await _forwards[tab.site.id]?.close();
      _forwards.remove(tab.site.id);
      _forwardRefs.remove(tab.site.id);
    }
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

  Future<void> _reload() async {
    final tab = _activeTab;
    if (tab?.controller case final controller?) {
      unawaited(controller.reload());
    }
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
      child: Column(
        children: [
          FloatingWindowHeader(
            leadingInset: Platform.isMacOS ? 88 : 0,
            leadingIcon: Icons.public,
            title: '${AppL10n.t.browserTitle} · ${widget.hostName}',
          ),
          if (_tabs.isNotEmpty) _tabStrip(context),
          _omniboxRow(context, scheme),
          Expanded(child: _content(context)),
        ],
      ),
    );
  }

  /// Tab strip styled like the session page's host tabs: chips with
  /// dividers, active chip highlighted, ＋ trailing.
  Widget _tabStrip(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    bool active(int index) => index == _active && !_home;
    return Container(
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
                onTap: () {
                  setState(() {
                    _active = i;
                    _home = false;
                    _newTabPending = false;
                  });
                  _syncOmniboxToActive();
                  unawaited(_persistSession());
                },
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

  /// Chrome-style toolbar: ← → ⟳ on the left, a rounded address pill to
  /// their right.
  Widget _omniboxRow(BuildContext context, ColorScheme scheme) {
    final tab = _activeTab;
    final controller = tab?.controller;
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
            onPressed: tab == null
                ? null
                : () async {
                    if (controller != null && await controller.canGoBack()) {
                      unawaited(controller.goBack());
                    } else {
                      _goHome();
                    }
                  },
          ),
          _navButton(
            scheme,
            key: const ValueKey('browser-forward'),
            icon: Icons.arrow_forward,
            onPressed: tab == null || !tab.canGoForward
                ? null
                : () async {
                    if (controller != null && await controller.canGoForward()) {
                      unawaited(controller.goForward());
                    }
                  },
          ),
          _navButton(
            scheme,
            key: const ValueKey('browser-reload'),
            icon: Icons.refresh,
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
                  // Room on both sides so long URLs do not run into the pill's
                  // rounded edges.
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

  Widget _navButton(
    ColorScheme scheme, {
    required Key key,
    required IconData icon,
    required VoidCallback? onPressed,
  }) {
    return IconButton(
      key: key,
      onPressed: onPressed,
      icon: Icon(icon),
      tooltip: '',
      style: IconButton.styleFrom(
        foregroundColor: scheme.onSurfaceVariant,
        disabledForegroundColor: scheme.onSurfaceVariant.withValues(
          alpha: 0.38,
        ),
        iconSize: 20,
        padding: EdgeInsets.zero,
        minimumSize: const Size(36, 36),
        fixedSize: const Size(36, 36),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
  }

  Widget _content(BuildContext context) {
    if (!_loaded) return const Center(child: CircularProgressIndicator());
    if (_home || _activeTab == null) {
      return _siteList(context);
    }
    final tab = _activeTab!;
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
            onPressed: () => unawaited(_openSite(tab.site)),
            icon: const Icon(Icons.refresh),
            label: Text(AppL10n.t.refresh),
          ),
        ],
      ),
    );
  }

  Widget _siteList(BuildContext context) {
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
        Expanded(
          child: _sites.isEmpty
              ? Center(child: Text(AppL10n.t.sitesEmpty))
              : ListView(
                  children: [
                    for (final site in _sites)
                      ListTile(
                        key: ValueKey('browser-site-${site.id}'),
                        leading: Icon(
                          site.scheme == 'https'
                              ? Icons.lock_outline
                              : Icons.link,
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
                ),
        ),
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
