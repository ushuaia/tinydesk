import 'dart:async';

import 'package:flutter/services.dart';

import '../data/workspace_session.dart';

/// Clears the WebView cookie jar so sessions from different hosts do not
/// bleed into each other. Cookies are keyed by domain (127.0.0.1), not by
/// port, so every host would otherwise share the same session.
class WebData {
  const WebData();

  static const _channel = MethodChannel('opencode/webdata');

  Future<void> clearCookies() async {
    try {
      await _channel.invokeMethod<void>('clearCookies');
    } catch (_) {}
  }

  /// Removes only the session cookie that belongs to [localPort]. Cookie
  /// names carry the port (`opencode_session_<port>`), so deleting one host
  /// must not wipe the other hosts' sessions.
  Future<void> clearSessionCookie(int localPort) =>
      clearCookie(sessionCookieName(localPort));

  /// Removes one cookie by name from the shared WebView cookie jar (used for
  /// OpenCode's port-named session cookies and DeepSeek Harness cookies).
  Future<void> clearCookie(String name) async {
    if (name.isEmpty) return;
    try {
      await _channel.invokeMethod<void>('clearSessionCookie', {'name': name});
    } catch (_) {}
  }

  /// Drops the cached web front end (HTML/JS/assets), service workers and
  /// IndexedDB, while keeping cookies and localStorage. Used when the
  /// opencode server version changes so the web view never runs a stale
  /// bundle against a newer API. A no-op on platforms without the channel.
  Future<void> clearWebCache() async {
    try {
      await _channel.invokeMethod<void>('clearWebCache');
    } catch (_) {}
  }

  /// The legacy session cookie that authenticates [localPort]'s older
  /// opencode server, read live from the WebView store. opencode 2.7+ uses
  /// a token instead (see OpencodeAuthStore); this remains the fallback for
  /// native HTTP features (project roots, favorite sync).
  Future<MapEntry<String, String>?> sessionCookie(int localPort) async {
    final cookies = await sessionCookies('http://127.0.0.1:$localPort/');
    return pickSessionCookie(cookies, localPort);
  }

  /// Reads the cookies the embedded WebView currently holds for [url].
  /// Used for legacy cookie authentication fallback and DeepSeek Harness
  /// cookie exchange/cleanup.
  Future<Map<String, String>> sessionCookies(String url) async {
    try {
      final list = await _channel.invokeListMethod<dynamic>(
        'getSessionCookies',
        {'url': url},
      );
      final cookies = <String, String>{};
      for (final entry in list ?? const []) {
        if (entry is Map) {
          final name = entry['name'];
          final value = entry['value'];
          if (name is String && value is String) cookies[name] = value;
        }
      }
      return cookies;
    } catch (_) {
      return const {};
    }
  }
}
