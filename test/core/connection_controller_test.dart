import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/core/connection_controller.dart';
import 'package:tinydesk/core/connection_state.dart';
import 'package:tinydesk/data/host.dart';
import 'package:tinydesk/ssh/ssh_errors.dart';

Host _sshHost() => const Host(
  id: 'h1',
  name: 'dev',
  type: 'ssh',
  host: 'example.com',
  port: 22,
  username: 'u',
  remotePort: 49374,
  localPort: 49375,
  autoStartServer: true,
);

void main() {
  test('initial snapshot is idle', () {
    final controller = ConnectionController();
    expect(controller.state.phase, ConnectionPhase.idle);
  });

  test('a rejected key fails without retrying', () async {
    var opens = 0;
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, pass, onUnknown, onChanged) async {
        opens++;
        throw const SshAuthFailed('key rejected');
      },
    );
    await controller.connect(_sshHost(), 'key');
    expect(controller.state.phase, ConnectionPhase.failed);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(opens, 1);
    controller.dispose();
  });

  test('a transient network failure also fails without retrying', () async {
    var opens = 0;
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, pass, onUnknown, onChanged) async {
        opens++;
        throw const NetworkUnreachable('offline');
      },
    );
    await controller.connect(_sshHost(), 'key');
    expect(controller.state.phase, ConnectionPhase.failed);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(opens, 1);
    controller.dispose();
  });

  test('a failed attempt blocks rapid retries during the cooldown', () async {
    var opens = 0;
    final controller = ConnectionController(
      opener: (host, key, pass, onUnknown, onChanged) async {
        opens++;
        throw const SshAuthFailed('key rejected');
      },
    );
    await controller.connect(_sshHost(), 'key');
    await controller.connect(_sshHost(), 'key');
    expect(opens, 1);
    controller.dispose();
  });

  test('a server-closed connection fails without retrying', () async {
    var opens = 0;
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, pass, onUnknown, onChanged) async {
        opens++;
        throw const SshServerClosed('server closed the connection');
      },
    );
    await controller.connect(_sshHost(), 'key');
    expect(controller.state.phase, ConnectionPhase.failed);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(opens, 1);
    controller.dispose();
  });
}
