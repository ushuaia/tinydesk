import 'dart:convert';

import '../ssh/tunnel_session.dart';
import 'browser_session.dart';
import 'site_store.dart';

class BrowserSyncResult {
  const BrowserSyncResult({
    required this.sites,
    required this.session,
    required this.sessionChanged,
  });

  final List<SiteEntry> sites;
  final BrowserSessionState session;

  /// True when the host's session is newer than the local one.
  final bool sessionChanged;
}

/// Syncs the browser's sites and open-tab state with the host's
/// `~/.tinydesk/browser/` folder.
///
/// Sites merge per entry (with tombstones); the open-tab session is a small
/// whole-file last-writer-wins record, which is enough for "continue where I
/// left off on the other device".
class BrowserSync {
  BrowserSync({required this.hostId, SiteStore? sites, BrowserSessionStore? sessions})
    : _sites = sites ?? SiteStore(hostId: hostId),
      _sessions = sessions ?? BrowserSessionStore(hostId: hostId);

  final String hostId;
  final SiteStore _sites;
  final BrowserSessionStore _sessions;

  static const _dirSuffix = '.tinydesk/browser';
  static const _sessionFile = 'session.json';

  Future<BrowserSessionState> loadLocalSession() => _sessions.load();

  Future<BrowserSyncResult> sync(
    TunnelSession tunnel,
    BrowserSessionState local,
  ) async {
    final sites = await _sites.syncRemote(tunnel);
    final remote = await _readRemoteSession(tunnel);
    if (remote == null) {
      // Unknown remote state (dropped link, busy SFTP, unreadable file):
      // never overwrite another device's open tabs.
      return BrowserSyncResult(
        sites: sites,
        session: local,
        sessionChanged: false,
      );
    }
    final localWins =
        local.stamp.isAfter(remote.stamp) ||
        local.stamp == remote.stamp;
    final chosen = localWins ? local : remote;
    if (localWins && local.tabs.isNotEmpty) {
      await _writeRemoteSession(tunnel, local);
    }
    await _sessions.save(chosen);
    return BrowserSyncResult(
      sites: sites,
      session: chosen,
      sessionChanged: !localWins,
    );
  }

  /// Pushes this device's open-tab state without pulling.
  Future<void> pushSession(
    TunnelSession tunnel,
    BrowserSessionState state,
  ) async {
    await _sessions.save(state);
    await _writeRemoteSession(tunnel, state);
  }

  /// Returns null when the remote state is unknown (a transport failure or
  /// unreadable file), as opposed to a missing file which means "no state".
  Future<BrowserSessionState?> _readRemoteSession(TunnelSession tunnel) async {
    try {
      final home = await tunnel.homeDirectory();
      final raw = await tunnel.readText('$home/$_dirSuffix/$_sessionFile');
      return BrowserSessionState.fromJson(jsonDecode(raw));
    } catch (error) {
      if (isRemoteNotFoundError(error)) return BrowserSessionState.empty;
      return null;
    }
  }

  Future<void> _writeRemoteSession(
    TunnelSession tunnel,
    BrowserSessionState state,
  ) async {
    try {
      final home = await tunnel.homeDirectory();
      var dir = home;
      for (final part in _dirSuffix.split('/').where((p) => p.isNotEmpty)) {
        dir = dir.endsWith('/') ? '$dir$part' : '$dir/$part';
        await tunnel.createDirectory(dir);
      }
      await tunnel.writeText(
        '$dir/$_sessionFile',
        jsonEncode(state.toJson()),
      );
    } catch (_) {}
  }
}
