import 'package:flutter/foundation.dart';

/// What the workspace should do next when the web page fails.
enum RecoveryAction {
  /// Nothing to do: healthy or cooling down.
  none,

  /// Clear the cached front end and rebuild the web view (one step).
  recover,

  /// The automatic step was already tried; show diagnostics + reconnect.
  needsUser,
}

@immutable
class RecoveryDecision {
  const RecoveryDecision(this.action, {this.reason});

  final RecoveryAction action;
  final String? reason;

  bool get isNoop => action == RecoveryAction.none;

  @override
  String toString() =>
      'RecoveryDecision($action${reason == null ? '' : ', $reason'})';
}

/// Two-step policy for one host's web view:
/// 1. `recover` — clear the cached front end + rebuild the web view once.
/// 2. `needsUser` — that step was tried; the UI offers diagnostics and a
///    full reconnect (reset web data + reconnect).
///
/// Deliberately no timeout/watchdog: a slow-but-healthy page must never be
/// reloaded behind the user's back.
class WorkspaceRecovery {
  WorkspaceRecovery({this.cooldown = const Duration(seconds: 4)})
    : assert(!cooldown.isNegative);

  final Duration cooldown;

  bool _recovered = false;
  bool _exhausted = false;
  DateTime? _lastAt;

  /// 0 = nothing tried on this page, 1 = the automatic step was used.
  int get level => _recovered ? 1 : 0;

  bool get exhausted => _exhausted;

  void reset() {
    _recovered = false;
    _exhausted = false;
    _lastAt = null;
  }

  RecoveryDecision onHealthy() {
    reset();
    return const RecoveryDecision(RecoveryAction.none, reason: 'healthy');
  }

  RecoveryDecision onUnhealthy({required DateTime now}) {
    if (_lastAt != null && now.difference(_lastAt!) < cooldown) {
      return const RecoveryDecision(RecoveryAction.none, reason: 'cooldown');
    }
    if (_recovered) {
      _exhausted = true;
      return const RecoveryDecision(
        RecoveryAction.needsUser,
        reason: 'exhausted',
      );
    }
    _lastAt = now;
    _recovered = true;
    return const RecoveryDecision(RecoveryAction.recover);
  }
}
