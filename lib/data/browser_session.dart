import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// One tab as persisted on the host: which site and which path was open.
class BrowserTabState {
  const BrowserTabState({required this.siteId, this.path = ''});

  final String siteId;
  final String path;

  Map<String, Object?> toJson() => {'siteId': siteId, 'path': path};

  static BrowserTabState? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final siteId = raw['siteId'];
    if (siteId is! String || siteId.isEmpty) return null;
    return BrowserTabState(
      siteId: siteId,
      path: raw['path'] is String ? raw['path'] as String : '',
    );
  }
}

/// The browser's open tabs on a host, shared across devices.
class BrowserSessionState {
  const BrowserSessionState({
    this.tabs = const [],
    this.active = 0,
    this.updatedAt,
  });

  final List<BrowserTabState> tabs;
  final int active;
  final DateTime? updatedAt;

  static const empty = BrowserSessionState();

  DateTime get stamp => updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0);

  Map<String, Object?> toJson() => {
    'tabs': [for (final tab in tabs) tab.toJson()],
    'active': active,
    'updatedAt': updatedAt?.toUtc().toIso8601String(),
  };

  static BrowserSessionState fromJson(Object? raw) {
    if (raw is! Map) return empty;
    final tabs = <BrowserTabState>[];
    final rawTabs = raw['tabs'];
    if (rawTabs is List) {
      for (final entry in rawTabs) {
        final tab = BrowserTabState.fromJson(entry);
        if (tab != null) tabs.add(tab);
      }
    }
    return BrowserSessionState(
      tabs: tabs,
      active: raw['active'] is int ? raw['active'] as int : 0,
      updatedAt: DateTime.tryParse('${raw['updatedAt'] ?? ''}'),
    );
  }
}

/// Device-local cache of the open-tab state for one host.
class BrowserSessionStore {
  BrowserSessionStore({required this.hostId});

  final String hostId;

  static const _prefix = 'browser.session.v1.';

  Future<BrowserSessionState> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_prefix$hostId');
      if (raw == null || raw.isEmpty) return BrowserSessionState.empty;
      return BrowserSessionState.fromJson(jsonDecode(raw));
    } catch (_) {
      return BrowserSessionState.empty;
    }
  }

  Future<void> save(BrowserSessionState state) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_prefix$hostId', jsonEncode(state.toJson()));
  }
}
