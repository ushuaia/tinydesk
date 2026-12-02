import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/ssh/ssh_errors.dart';

void main() {
  test('maps socket errors to network unreachable', () {
    final error = mapSshException(
      const SocketExceptionLike('Connection refused'),
      host: '10.0.0.2',
      port: 22,
    );
    expect(error, isA<NetworkUnreachable>());
    expect(error.userMessage, contains('Cannot reach'));
  });

  test('maps an explicit auth failure to key rejected', () {
    final error = mapSshException(
      SSHAuthFailError('all authentication methods failed'),
      host: '10.0.0.2',
      port: 22,
    );
    expect(error, isA<SshAuthFailed>());
  });

  // The server aborting auth is usually a per-source rate limit, not a wrong
  // key. This distinction is the whole point of the type-based mapping.
  test('maps an aborted auth to a rate-limit message, not key rejected', () {
    final error = mapSshException(
      SSHAuthAbortError('authentication aborted'),
      host: '10.0.0.2',
      port: 22,
    );
    expect(error, isA<SshAuthAborted>());
    expect(error, isNot(isA<SshAuthFailed>()));
    expect(error.userMessage, contains('rate'));
  });

  test('maps a server-side disconnect during auth to server closed', () {
    final error = mapSshException(
      SSHDisconnectError(11, 'connection closed by server'),
      host: '10.0.0.2',
      port: 22,
    );
    expect(error, isA<SshServerClosed>());
    expect(error.userMessage, contains('rate'));
  });

  test('maps host key failure', () {
    final error = mapSshException(
      SSHHostkeyError('host key verification failed'),
      host: '10.0.0.2',
      port: 22,
    );
    expect(error, isA<HostKeyMismatch>());
  });

  test('maps an undecodable key to a local key problem', () {
    final error = mapSshException(
      SSHKeyDecodeError('bad key'),
      host: '10.0.0.2',
      port: 22,
    );
    expect(error, isA<SshKeyInvalid>());
  });
}

class SocketExceptionLike implements Exception {
  const SocketExceptionLike(this.message);
  final String message;
  @override
  String toString() => 'SocketException: $message';
}
