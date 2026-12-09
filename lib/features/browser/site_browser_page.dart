import 'dart:async';

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/app_language.dart';
import '../../data/site_store.dart';
import '../../ssh/port_forward.dart';
import '../../ssh/tunnel_session.dart';
import '../workspace/floating_window_header.dart';

/// Chrome-style browser for the host's intranet sites.
///
/// Sites are plain `host:port` forwards through the SSH tunnel: the WebView
/// loads `http://127.0.0.1:<localPort>` and all traffic leaves the machine
/// from the server. The navigation page lists the saved sites.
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
  /// per operation so an automatic reconnect never leaves the page forwarding
  /// through a dead session.
  final TunnelSession? Function() tunnel;

  /// 本机 does not need a tunnel: sites open directly from this machine.
  final bool isLocal;

  @override
  State<SiteBrowserPage> createState() => _SiteBrowserPageState();
}

class _SiteBrowserPageState extends State<SiteBrowserPage> {
  List<SiteEntry> _sites = const [];
  bool _home = true;
  bool _loaded = false;
  SiteEntry? _activeSite;
  LocalForward? _forward;
  WebViewController? _controller;
  String? _loadError;
  final TextEditingController _omnibox = TextEditingController();
  bool _editingOmnibox = false;

  @override
  void initState() {
    super.initState();
    unawaited(_boot());
  }

  @override
  void dispose() {
    unawaited(_forward?.close());
    _forward = null;
    _omnibox.dispose();
    super.dispose();
  }

  Future<void> _boot() async {
    final sites = await widget.store.load();
    if (!mounted) return;
    setState(() {
      _sites = sites;
      _loaded = true;
    });
  }

  bool get _onSite => !_home && _activeSite != null;

  SiteEntry? _siteForTarget(Uri uri) {
    for (final site in _sites) {
      if (site.matchesTarget(uri)) return site;
    }
    return null;
  }

  Future<void> _openSite(SiteEntry site, {String? pathOverride}) async {
    var entry = site;
    if (entry.localPort == null) {
      entry = await widget.store.upsert(entry);
      await _reloadSites();
    }
    if (widget.isLocal) {
      // 本机: no tunnel needed, the traffic already originates here.
      await _startWebView(entry, entry.targetUri(pathOverride: pathOverride));
      return;
    }
    final tunnel = widget.tunnel();
    if (tunnel == null) {
      setState(() {
        _home = false;
        _activeSite = entry;
        _loadError = AppL10n.t.connectionNotReady;
      });
      return;
    }
    try {
      await _forward?.close();
      _forward = null;
      if (tunnel is SshTunnelSession) {
        _forward = await tunnel.openSiteForward(
          remoteHost: entry.targetHost,
          remotePort: entry.targetPort,
          localPort: entry.localPort!,
        );
      } else {
        throw StateError('forwarding unsupported');
      }
      await _startWebView(entry, entry.localUri(pathOverride: pathOverride));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _home = false;
        _activeSite = entry;
        _loadError = AppL10n.t.browserLoadFailed(error.toString());
      });
    }
  }

  Future<void> _startWebView(SiteEntry site, Uri initialUrl) async {
    final controller = _controller ??= _createController();
    setState(() {
      _home = false;
      _activeSite = site;
      _loadError = null;
      _omnibox.text = site
          .targetUri(
            pathOverride:
                initialUrl.path +
                (initialUrl.hasQuery ? '?${initialUrl.query}' : ''),
          )
          .toString();
    });
    await controller.loadRequest(initialUrl);
  }

  WebViewController _createController() {
    return WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) => _rewrite(request),
          onUrlChange: (change) {
            if (change.url != null) _updateOmnibox(Uri.parse(change.url!));
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame == true && error.errorCode != -999) {
              if (mounted) {
                setState(() {
                  _loadError = AppL10n.t.browserLoadFailed(error.description);
                });
              }
            }
          },
        ),
      );
  }

  /// Redirects absolute links back to the site's own intranet host into the
  /// local forward, and switches tunnels when the link points at another
  /// saved site.
  NavigationDecision _rewrite(NavigationRequest request) {
    final uri = Uri.tryParse(request.url);
    if (uri == null || _activeSite == null) return NavigationDecision.navigate;
    final other = _siteForTarget(uri);
    if (other != null && other.id != _activeSite!.id) {
      unawaited(
        _openSite(
          other,
          pathOverride:
              '${uri.path}${uri.query.isEmpty ? '' : '?${uri.query}'}',
        ),
      );
      return NavigationDecision.prevent;
    }
    if (_activeSite!.matchesTarget(uri) && _activeSite!.localPort != null) {
      final rewritten = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: _activeSite!.localPort,
        path: uri.path,
        query: uri.query.isEmpty ? null : uri.query,
      );
      if (rewritten.toString() != request.url) {
        unawaited(_controller?.loadRequest(rewritten));
        return NavigationDecision.prevent;
      }
    }
    return NavigationDecision.navigate;
  }

  void _updateOmnibox(Uri uri) {
    if (_editingOmnibox) return;
    final site = _activeSite;
    if (site != null && uri.host == '127.0.0.1' && uri.port == site.localPort) {
      _omnibox.text = site
          .targetUri(
            pathOverride: uri.path + (uri.hasQuery ? '?${uri.query}' : ''),
          )
          .toString();
    } else {
      _omnibox.text = uri.toString();
    }
  }

  Future<void> _reloadSites() async {
    final sites = await widget.store.load();
    if (!mounted) return;
    setState(() => _sites = sites);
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
    // 新增后直接打开，省一次点击。
    if (existing == null) unawaited(_openSite(saved));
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
    if (_activeSite?.id == site.id) unawaited(_goHome());
  }

  Future<void> _goHome() async {
    await _forward?.close();
    _forward = null;
    if (!mounted) return;
    setState(() {
      _home = true;
      _activeSite = null;
      _loadError = null;
    });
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
          Container(
            key: const ValueKey('browser-toolbar'),
            height: 44,
            decoration: BoxDecoration(
              color: scheme.surface,
              border: Border(
                bottom: BorderSide(color: scheme.outlineVariant, width: 0.5),
              ),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                IconButton(
                  onPressed: _onSite ? () => unawaited(_goHome()) : null,
                  icon: const Icon(Icons.home_outlined),
                  iconSize: 20,
                  tooltip: '',
                ),
                Expanded(
                  child: TextField(
                    controller: _omnibox,
                    style: const TextStyle(fontSize: 13),
                    decoration: const InputDecoration(
                      isDense: true,
                      border: OutlineInputBorder(),
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                    ),
                    onTapOutside: (_) =>
                        setState(() => _editingOmnibox = false),
                    onTap: () => setState(() => _editingOmnibox = true),
                    textInputAction: TextInputAction.go,
                    onSubmitted: (value) => unawaited(_submitOmnibox(value)),
                  ),
                ),
                IconButton(
                  onPressed: _onSite ? () => unawaited(_reload()) : null,
                  icon: const Icon(Icons.refresh),
                  iconSize: 20,
                  tooltip: '',
                ),
              ],
            ),
          ),
          Expanded(child: _content(context)),
        ],
      ),
    );
  }

  Widget _content(BuildContext context) {
    if (_onSite) {
      if (_loadError != null) {
        return _errorView(context, _loadError!);
      }
      final controller = _controller;
      if (controller == null) {
        return const Center(child: CircularProgressIndicator());
      }
      return WebViewWidget(controller: controller);
    }
    if (!_loaded) return const Center(child: CircularProgressIndicator());
    return _siteList(context);
  }

  Widget _errorView(BuildContext context, String message) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _activeSite == null
                ? null
                : () => unawaited(_openSite(_activeSite!)),
            icon: const Icon(Icons.refresh),
            label: Text(AppL10n.t.refresh),
          ),
        ],
      ),
    );
  }

  Future<void> _reload() async {
    final controller = _controller;
    if (controller != null) unawaited(controller.reload());
  }

  Future<void> _submitOmnibox(String value) async {
    final text = value.trim();
    if (text.isEmpty) return;
    final uri = Uri.tryParse(text.contains('://') ? text : 'http://$text');
    if (uri == null || uri.host.isEmpty) return;
    final site = _siteForTarget(uri);
    if (site != null) {
      await _openSite(
        site,
        pathOverride: '${uri.path}${uri.query.isEmpty ? '' : '?${uri.query}'}',
      );
      return;
    }
    if (_activeSite != null && _activeSite!.matchesTarget(uri)) {
      await _openSite(
        _activeSite!,
        pathOverride: '${uri.path}${uri.query.isEmpty ? '' : '?${uri.query}'}',
      );
      return;
    }
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(AppL10n.t.siteNotInList)));
    }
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
                        onTap: () => unawaited(_openSite(site)),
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
  late final TextEditingController _host = TextEditingController(
    text: widget.existing?.targetHost ?? '',
  );
  late final TextEditingController _port = TextEditingController(
    text: widget.existing == null ? '' : '${widget.existing!.targetPort}',
  );
  late final TextEditingController _path = TextEditingController(
    text: widget.existing?.path ?? '',
  );
  late String _scheme = widget.existing?.scheme ?? 'http';

  @override
  void dispose() {
    _name.dispose();
    _host.dispose();
    _port.dispose();
    _path.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    final host = _host.text.trim();
    final port = int.tryParse(_port.text.trim());
    if (name.isEmpty || host.isEmpty || port == null || port <= 0) return;
    Navigator.pop(
      context,
      SiteEntry(
        id: widget.existing?.id ?? newSiteId('s'),
        name: name,
        scheme: _scheme,
        targetHost: host,
        targetPort: port,
        path: _path.text.trim(),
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
              controller: _name,
              autofocus: widget.existing == null,
              decoration: InputDecoration(labelText: AppL10n.t.siteName),
            ),
            const SizedBox(height: 8),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'http', label: Text('HTTP')),
                ButtonSegment(value: 'https', label: Text('HTTPS')),
              ],
              selected: {_scheme},
              onSelectionChanged: (selection) =>
                  setState(() => _scheme = selection.first),
            ),
            if (_scheme == 'https')
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  AppL10n.t.siteHttpsWarning,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            TextField(
              controller: _host,
              decoration: InputDecoration(labelText: AppL10n.t.siteHost),
            ),
            TextField(
              controller: _port,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(labelText: AppL10n.t.sitePort),
            ),
            TextField(
              controller: _path,
              decoration: InputDecoration(labelText: AppL10n.t.sitePath),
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
