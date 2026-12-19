import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../ssh/tunnel_session.dart';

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
    this.updatedAt,
    this.deleted = false,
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

  /// Last edit time, used to merge this device with the host's copy.
  final DateTime? updatedAt;

  /// Soft delete so an offline device cannot resurrect a removed site.
  final bool deleted;

  DateTime get stamp => updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0);

  /// The URL the WebView loads, `http://127.0.0.1:<localPort><path>`.
  Uri localUri({String? pathOverride}) {
    return _buildUri(
      scheme: 'http',
      host: '127.0.0.1',
      port: localPort ?? 0,
      rawPath: pathOverride ?? path,
    );
  }

  /// The real intranet address, for display in the omnibox.
  Uri targetUri({String? pathOverride}) {
    return _buildUri(
      scheme: scheme,
      host: targetHost,
      port: targetPort,
      rawPath: pathOverride ?? path,
    );
  }

  /// [rawPath] may carry a query (`/vnc.html?autoconnect=1`). Split it before
  /// building the URI, otherwise `Uri(path: ...)` percent-encodes the `?` into
  /// the path (`%3F`) and the server looks for a file that does not exist.
  static Uri _buildUri({
    required String scheme,
    required String host,
    required int port,
    required String rawPath,
  }) {
    final clean = rawPath.isEmpty || rawPath.startsWith('/')
        ? rawPath
        : '/$rawPath';
    final queryIndex = clean.indexOf('?');
    final pathPart = queryIndex < 0 ? clean : clean.substring(0, queryIndex);
    final queryPart = queryIndex < 0 ? '' : clean.substring(queryIndex + 1);
    return Uri(
      scheme: scheme,
      host: host,
      port: port,
      path: pathPart,
      query: queryPart.isEmpty ? null : queryPart,
    );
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
    DateTime? updatedAt,
    bool? deleted,
  }) {
    return SiteEntry(
      id: id,
      name: name ?? this.name,
      scheme: scheme ?? this.scheme,
      targetHost: targetHost ?? this.targetHost,
      targetPort: targetPort ?? this.targetPort,
      path: path ?? this.path,
      localPort: localPort ?? this.localPort,
      updatedAt: updatedAt ?? this.updatedAt,
      deleted: deleted ?? this.deleted,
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
    'updatedAt': updatedAt?.toUtc().toIso8601String(),
    'deleted': deleted,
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
      updatedAt: DateTime.tryParse('${raw['updatedAt'] ?? ''}'),
      deleted: raw['deleted'] == true,
    );
  }
}

/// Per-id merge: newer edit wins, a tombstone wins ties.
List<SiteEntry> mergeSites(List<SiteEntry> local, List<SiteEntry> remote) {
  final merged = <String, SiteEntry>{};
  for (final site in [...local, ...remote]) {
    final current = merged[site.id];
    if (current == null || _siteWins(site, current)) {
      merged[site.id] = site;
    }
  }
  final out = merged.values.toList()..sort((a, b) => a.name.compareTo(b.name));
  return out;
}

bool _siteWins(SiteEntry candidate, SiteEntry current) {
  if (candidate.stamp.isAfter(current.stamp)) return true;
  return candidate.stamp == current.stamp &&
      candidate.deleted &&
      !current.deleted;
}

/// Per-host list of intranet sites, stored on the device and synced with the
/// host's `~/.tinydesk/browser/sites.json`.
class SiteStore {
  SiteStore({required this.hostId});

  final String hostId;

  static const _prefix = 'sites.v1.';

  /// First free loopback port for site forwards, kept clear of the hosts'
  /// opencode ports (49375+).
  static const _portStart = 49390;

  /// Every entry, tombstones included (for merging with other devices).
  Future<List<SiteEntry>> all() async {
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

  /// The visible list.
  Future<List<SiteEntry>> load() async {
    final sites = await all();
    return [
      for (final site in sites)
        if (!site.deleted) site,
    ];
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
    final entry = site.copyWith(
      localPort: localPort,
      updatedAt: DateTime.now(),
      deleted: false,
    );
    if (index >= 0) {
      sites[index] = entry;
    } else {
      sites.add(entry);
    }
    await save(sites);
    return entry;
  }

  Future<void> remove(String id) async {
    final sites = await all();
    final index = sites.indexWhere((entry) => entry.id == id);
    if (index < 0) return;
    sites[index] = sites[index].copyWith(
      deleted: true,
      updatedAt: DateTime.now(),
    );
    await save(sites);
  }

  /// Pull-merge-push the site list with the host's
  /// `~/.tinydesk/browser/sites.json`. Returns the merged visible list.
  Future<List<SiteEntry>> syncRemote(TunnelSession session) async {
    final local = await all();
    List<SiteEntry> remote = const [];
    var remoteExists = false;
    var remoteKnown = false;
    try {
      final home = await session.homeDirectory();
      var dir = home;
      for (final part in _rootSuffix.split('/').where((p) => p.isNotEmpty)) {
        dir = dir.endsWith('/') ? '$dir$part' : '$dir/$part';
        await session.createDirectory(dir);
      }
      try {
        final raw = await session.readText('$dir/sites.json');
        remoteExists = true;
        final decoded = jsonDecode(raw);
        if (decoded is Map && decoded['sites'] is List) {
          remote = [
            for (final entry in decoded['sites'] as List)
              ?SiteEntry.fromJson(entry),
          ];
        }
        remoteKnown = true;
      } catch (error) {
        // A missing file just means this host has no list yet; anything else
        // (dropped link, busy SFTP, unreadable file) leaves its state unknown.
        remoteKnown = isRemoteNotFoundError(error);
      }
    } catch (_) {
      // Directory setup or transport failure: remote state unknown.
    }
    if (!remoteKnown) {
      // Never merge or push against an unknown remote: that could drop sites
      // another device wrote.
      return [
        for (final site in local)
          if (!site.deleted) site,
      ];
    }
    final merged = mergeSites(local, remote);
    if (!remoteExists || _canonical(remote) != _canonical(merged)) {
      try {
        final home = await session.homeDirectory();
        final path = '$home/$_rootSuffix/sites.json';
        await session.writeText(
          path,
          jsonEncode({
            'version': 1,
            'sites': [for (final site in merged) site.toJson()],
          }),
        );
      } catch (_) {}
    }
    await save(merged);
    return [
      for (final site in merged)
        if (!site.deleted) site,
    ];
  }

  static const _rootSuffix = '.tinydesk/browser';

  String _canonical(List<SiteEntry> sites) {
    final sorted = [...sites]..sort((a, b) => a.id.compareTo(b.id));
    return jsonEncode([for (final site in sorted) site.toJson()]);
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
