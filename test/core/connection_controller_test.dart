import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/core/connection_controller.dart';
import 'package:tinydesk/core/connection_state.dart';
import 'package:tinydesk/data/host.dart';
import 'package:tinydesk/ssh/ssh_errors.dart';

Host _sshHost() => const Host(
  id: 'h1',
  name: 'test',
  type: 'ssh',
  host: 'example.com',
  port: 22,
  username: 'u',
  remotePort: 49374,
  localPort: 49375,
  autoStartServer: true,
);

void main() {
  test('backoff starts at 1 minute and caps at 15 minutes', () {
    final backoff = Backoff();
    expect(backoff.next(0), const Duration(seconds: 60));
    expect(backoff.next(1), const Duration(seconds: 120));
    expect(backoff.next(2), const Duration(seconds: 240));
    expect(backoff.next(3), const Duration(seconds: 480));
    expect(backoff.next(10), const Duration(seconds: 900));
  });

  test('initial snapshot is idle', () {
    final controller = ConnectionController();
    expect(controller.state.phase, ConnectionPhase.idle);
  });

  test('a rejected key retries exactly once, then stops', () async {
    var opens = 0;
    final controller = ConnectionController(
      authRetryDelay: const Duration(milliseconds: 20),
      opener: (host, key, pass, onUnknown, onChanged) async {
        opens++;
        throw const SshAuthFailed('key rejected');
      },
    );
    await controller.connect(_sshHost(), 'key');
    expect(controller.state.phase, ConnectionPhase.reconnecting);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(opens, 2);
    expect(controller.state.phase, ConnectionPhase.failed);
    controller.dispose();
  });

  test('host key mismatch is not retried automatically', () async {
    final controller = ConnectionController(
      authRetryDelay: const Duration(milliseconds: 20),
      opener: (host, key, pass, onUnknown, onChanged) async =>
          throw const HostKeyMismatch('changed'),
    );
    await controller.connect(_sshHost(), 'key', attempt: 1);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(controller.state.phase, ConnectionPhase.failed);
    controller.dispose();
  });

  test('transient network failures still schedule a retry', () async {
    final controller = ConnectionController(
      opener: (host, key, pass, onUnknown, onChanged) async =>
          throw const NetworkUnreachable('offline'),
    );
    await controller.connect(_sshHost(), 'key', attempt: 1);
    expect(controller.state.phase, ConnectionPhase.reconnecting);
    controller.dispose();
  });
}
