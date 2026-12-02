import 'package:dartssh2/dartssh2.dart';

import '../core/app_language.dart';

/// SSH failures, classified by what actually happened so the UI can name the
/// real cause. Ordering matters: a server-side rate limit must never be
/// reported as "your key is wrong".
sealed class SshError implements Exception {
  const SshError(this.userMessage, {this.cause});

  final String userMessage;
  final Object? cause;

  @override
  String toString() => '$runtimeType: $userMessage';
}

class NetworkUnreachable extends SshError {
  const NetworkUnreachable(super.userMessage, {super.cause});
}

/// The server or the port forward dropped the connection before/while
/// authenticating. Commonly a per-source rate limit.
class SshServerClosed extends SshError {
  const SshServerClosed(super.userMessage, {super.cause});
}

/// Authentication was aborted by the server (not a wrong-key verdict).
class SshAuthAborted extends SshError {
  const SshAuthAborted(super.userMessage, {super.cause});
}

class SshAuthFailed extends SshError {
  const SshAuthFailed(super.userMessage, {super.cause});
}

/// The private key itself could not be decoded/decrypted.
class SshKeyInvalid extends SshError {
  const SshKeyInvalid(super.userMessage, {super.cause});
}

class HostKeyMismatch extends SshError {
  const HostKeyMismatch(super.userMessage, {super.cause});
}

class TunnelFailed extends SshError {
  const TunnelFailed(super.userMessage, {super.cause});
}

class UnknownSshError extends SshError {
  const UnknownSshError(super.userMessage, {super.cause});
}

/// Maps a dartssh2 exception to a user-facing [SshError].
///
/// Classifies by exception **type** first; string matching is only a last
/// resort for socket-level errors. The previous string-only mapping turned
/// `SSHAuthAbortError` / `SSHDisconnectError` into "key rejected", which sent
/// debugging in the wrong direction.
SshError mapSshException(
  Object error, {
  required String host,
  required int port,
}) {
  if (error is SSHAuthFailError) {
    return SshAuthFailed(AppL10n.t.keyRejected, cause: error);
  }
  if (error is SSHAuthAbortError) {
    return SshAuthAborted(AppL10n.t.sshAuthAborted, cause: error);
  }
  if (error is SSHDisconnectError ||
      error is SSHHandshakeError ||
      error is SSHPacketError ||
      error is SSHStateError ||
      error is SSHInternalError) {
    return SshServerClosed(AppL10n.t.sshServerClosed, cause: error);
  }
  if (error is SSHKeyDecodeError) {
    return SshKeyInvalid(AppL10n.t.sshKeyInvalid, cause: error);
  }
  if (error is SSHHostkeyError) {
    return HostKeyMismatch(AppL10n.t.hostKeyVerificationFailed, cause: error);
  }
  if (error is SSHSocketError) {
    return NetworkUnreachable(
      AppL10n.t.cannotReachHost(host, port.toString()),
      cause: error,
    );
  }
  final text = error.toString().toLowerCase();
  if (text.contains('socket') ||
      text.contains('connection refused') ||
      text.contains('timed out') ||
      text.contains('network is unreachable') ||
      text.contains('no route to host')) {
    return NetworkUnreachable(
      AppL10n.t.cannotReachHost(host, port.toString()),
      cause: error,
    );
  }
  return UnknownSshError(
    AppL10n.t.sshConnectFailed(error.toString()),
    cause: error,
  );
}
