import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// One intranet site the user wants to open through the host's SSH tunnel.
class SiteEntry {
  const SiteEntry({
    required this.id,
    required this.name,
    this.scheme = 'http',
    required this.targetHost,
    required this.targetPort,
    this.path = '',
    this.localPort,
  });

  final String id;
  final String name;

  /// `http` or `https`. HTTPS entries cannot pass certificate validation
  /// in the embedded WebView (it would see `127.0.0.1`), so `http` is the
  /// default and HTTPS carries a warning in the UI.
  final String scheme;
  final String targetHost;
  final int targetPort;

  /// Optional initial path, e.g. `/d/abc`.
  final String path;

  /// Local loopback port the tunnel listens on. Assigned on first open so
  /// restarts keep the same address (and its cookies).
  final int? localPort;

  /// The URL the WebView loads, `http://127.0.0.1:<localPort><path>`.
  Uri localUri({String? pathOverride}) {
    final port = localPort ?? 0;
    final p = (pathOverride ?? path);
    final clean = p.isEmpty || p.startsWith('/') ? p : '/$p';
    return Uri(scheme: 'http', host: '127.0.0.1', port: port, path: clean);
  }

  /// The real intranet address, for display in the omnibox.
  Uri targetUri({String? pathOverride}) {
    final p = pathOverride ?? path;
    final clean = p.isEmpty || p.startsWith('/') ? p : '/$p';
    return Uri(scheme: scheme, host: targetHost, port: targetPort, path: clean);
  }

  /// True when [uri] points at this site's real target.
  bool matchesTarget(Uri uri) =>
      uri.host == targetHost && uri.port == targetPort;

  SiteEntry copyWith({
    String? name,
    String? scheme,
    String? targetHost,
    int? targetPort,
    String? path,
    int? localPort,
  }) {
    return SiteEntry(
      id: id,
      name: name ?? this.name,
      scheme: scheme ?? this.scheme,
      targetHost: targetHost ?? this.targetHost,
      targetPort: targetPort ?? this.targetPort,
      path: path ?? this.path,
      localPort: localPort ?? this.localPort,
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'scheme': scheme,
    'targetHost': targetHost,
    'targetPort': targetPort,
    'path': path,
    'localPort': localPort,
  };

  static SiteEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final name = raw['name'];
    final targetHost = raw['targetHost'];
    final targetPort = raw['targetPort'];
    if (id is! String ||
        id.isEmpty ||
        name is! String ||
        targetHost is! String ||
        targetHost.isEmpty ||
        targetPort is! int) {
      return null;
    }
    return SiteEntry(
      id: id,
      name: name,
      scheme: raw['scheme'] is String ? raw['scheme'] as String : 'http',
      targetHost: targetHost,
      targetPort: targetPort,
      path: raw['path'] is String ? raw['path'] as String : '',
      localPort: raw['localPort'] is int ? raw['localPort'] as int : null,
    );
  }
}

/// Per-host list of intranet sites, stored on the device.
class SiteStore {
  SiteStore({required this.hostId});

  final String hostId;

  static const _prefix = 'sites.v1.';

  /// First free loopback port for site forwards, kept clear of the hosts'
  /// opencode ports (49375+).
  static const _portStart = 49390;

  Future<List<SiteEntry>> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_prefix$hostId');
      if (raw == null || raw.isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [for (final entry in decoded) ?SiteEntry.fromJson(entry)];
    } catch (_) {
      return const [];
    }
  }

  Future<void> save(List<SiteEntry> sites) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '$_prefix$hostId',
      jsonEncode([for (final site in sites) site.toJson()]),
    );
  }

  /// Inserts or updates [site], assigning a free local port to a new entry.
  Future<SiteEntry> upsert(SiteEntry site) async {
    final sites = List<SiteEntry>.of(await load());
    final index = sites.indexWhere((entry) => entry.id == site.id);
    final localPort =
        site.localPort ??
        _nextPort(sites.where((entry) => entry.id != site.id));
    final entry = site.copyWith(localPort: localPort);
    if (index >= 0) {
      sites[index] = entry;
    } else {
      sites.add(entry);
    }
    await save(sites);
    return entry;
  }

  Future<void> remove(String id) async {
    final sites = await load();
    await save([
      for (final entry in sites)
        if (entry.id != id) entry,
    ]);
  }

  int _nextPort(Iterable<SiteEntry> others) {
    final used = others.map((entry) => entry.localPort).nonNulls.toSet();
    var port = _portStart;
    while (used.contains(port)) {
      port++;
    }
    return port;
  }
}

/// Client-side site ids, unique across devices without coordination.
String newSiteId(String prefix) {
  final micros = DateTime.now().microsecondsSinceEpoch;
  final salt = DateTime.now().microsecondsSinceEpoch
      .remainder(1 << 20)
      .toRadixString(36);
  return '${prefix}_${micros.toRadixString(36)}$salt';
}
