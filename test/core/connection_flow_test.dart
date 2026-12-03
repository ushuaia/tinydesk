import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/data/shell_session.dart';
import 'package:tinydesk/core/connection_controller.dart';
import 'package:tinydesk/core/connection_state.dart';
import 'package:tinydesk/data/host.dart';
import 'package:tinydesk/data/remote_file.dart';
import 'package:tinydesk/opencode/opencode_client.dart';
import 'package:tinydesk/ssh/ssh_errors.dart';
import 'package:tinydesk/ssh/tunnel_session.dart';

class FakeSession implements TunnelSession {
  FakeSession({this.online = true});

  final bool online;
  int probes = 0;
  bool isClosed = false;
  int keepAlives = 0;
  final Completer<void> _closed = Completer<void>();

  void simulateDrop() {
    if (!_closed.isCompleted) _closed.complete();
  }

  @override
  Future<void> get closed => _closed.future;

  @override
  Future<ServerStatus> probe(String baseUrl) async {
    probes++;
    return online ? ServerStatus.online : ServerStatus.offline;
  }

  @override
  Future<String> createPairLink(String localBaseUrl) async =>
      'http://127.0.0.1:49374/auth/connect/test';

  @override
  Future<void> startService() async {}

  @override
  Future<List<RemoteFile>> listDirectory(String path) async => [];

  @override
  Future<String> readText(String path) async => '';

  @override
  Future<Uint8List> readBytes(String path) async => Uint8List(0);

  @override
  Future<Uint8List> readHead(String path, int length) async => Uint8List(0);

  @override
  Future<String> runCommand(String command) async => '';

  @override
  Future<void> delete(String path) async {}

  @override
  Future<void> writeText(String path, String content) async {}

  @override
  Future<void> createDirectory(String path) async {}

  @override
  Future<void> downloadFile(String remotePath, File destination) async {}

  @override
  Future<DateTime?> statModified(String path) async => null;

  @override
  Future<String> homeDirectory() async => '/home/test';

  @override
  Future<ShellSession> openShell({int width = 80, int height = 24}) {
    throw UnimplementedError();
  }

  @override
  Future<void> keepAlive() async {
    keepAlives++;
  }

  @override
  Future<void> close() async {
    isClosed = true;
  }
}

Host buildHost({bool autoStart = false}) => Host(
  id: 'h1',
  name: 'dev',
  host: '10.0.0.2',
  port: 22,
  username: 'me',
  remotePort: 49374,
  localPort: 49375,
  autoStartServer: autoStart,
);

Future<void> _waitUntil(bool Function() done) async {
  for (var i = 0; i < 500 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  test('connect walks phases and lands on ready', () async {
    final session = FakeSession();
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, passphrase, onUnknown, onChanged) async => session,
    );

    final phases = <ConnectionPhase>[];
    controller.addListener(() => phases.add(controller.state.phase));

    await controller.connect(buildHost(), 'KEY');

    expect(phases, [
      ConnectionPhase.sshConnecting,
      ConnectionPhase.tunneling,
      ConnectionPhase.probing,
      ConnectionPhase.ready,
    ]);
    expect(controller.state.phase, ConnectionPhase.ready);
  });

  test('offline without auto-start fails with a readable message', () async {
    final session = FakeSession(online: false);
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, passphrase, onUnknown, onChanged) async => session,
    );

    await controller.connect(buildHost(), 'KEY');

    expect(controller.state.phase, ConnectionPhase.failed);
    expect(controller.state.message, contains('not responding'));
  });

  test('offline with auto-start retries the probe once', () async {
    final session = FakeSession(online: false);
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, passphrase, onUnknown, onChanged) async => session,
    );

    await controller.connect(buildHost(autoStart: true), 'KEY');

    expect(session.probes, 2);
    expect(controller.state.phase, ConnectionPhase.failed);
  });

  test('disconnect closes the session and returns to idle', () async {
    final session = FakeSession();
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, passphrase, onUnknown, onChanged) async => session,
    );

    await controller.connect(buildHost(), 'KEY');
    await controller.disconnect();

    expect(session.isClosed, isTrue);
    expect(controller.state.phase, ConnectionPhase.idle);
  });

  test('connect closes the previous session before reconnecting', () async {
    final first = FakeSession();
    final second = FakeSession();
    var opens = 0;
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, passphrase, onUnknown, onChanged) async {
        opens++;
        return opens == 1 ? first : second;
      },
    );

    await controller.connect(buildHost(), 'KEY');
    await controller.connect(buildHost(), 'KEY');

    expect(first.isClosed, isTrue);
    expect(controller.state.phase, ConnectionPhase.ready);
    await controller.disconnect();
  });

  test('a session drop reconnects because it had been ready', () async {
    final sessions = <FakeSession>[];
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      autoReconnectDelays: const [Duration(milliseconds: 10)],
      opener: (host, key, passphrase, onUnknown, onChanged) async {
        final session = FakeSession();
        sessions.add(session);
        return session;
      },
    );

    await controller.connect(buildHost(), 'KEY');
    expect(controller.state.phase, ConnectionPhase.ready);

    sessions.single.simulateDrop();
    await _waitUntil(
      () =>
          sessions.length == 2 &&
          controller.state.phase == ConnectionPhase.ready,
    );

    expect(sessions, hasLength(2));
    expect(sessions.first.isClosed, isTrue);
    expect(controller.state.phase, ConnectionPhase.ready);
    await controller.disconnect();
  });

  test(
    'a session drop does not retry when auto reconnect is disabled',
    () async {
      final session = FakeSession();
      var opens = 0;
      final controller = ConnectionController(
        retryCooldown: Duration.zero,
        autoReconnectDelays: const [],
        opener: (host, key, passphrase, onUnknown, onChanged) async {
          opens++;
          return session;
        },
      );

      await controller.connect(buildHost(), 'KEY');
      session.simulateDrop();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(controller.state.phase, ConnectionPhase.failed);
      expect(opens, 1);
      await controller.disconnect();
    },
  );

  test('auto reconnect stops after the configured budget', () async {
    var opens = 0;
    late FakeSession first;
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      autoReconnectDelays: const [
        Duration(milliseconds: 5),
        Duration(milliseconds: 5),
      ],
      opener: (host, key, passphrase, onUnknown, onChanged) async {
        opens++;
        if (opens == 1) {
          first = FakeSession();
          return first;
        }
        throw const NetworkUnreachable('offline');
      },
    );

    await controller.connect(buildHost(), 'KEY');
    first.simulateDrop();
    await _waitUntil(() => opens == 3);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    // 1 initial dial + 2 automatic attempts, then it stops.
    expect(opens, 3);
    expect(controller.state.phase, ConnectionPhase.failed);
    await controller.disconnect();
  });

  test('a server auth abort stops the reconnect chain at once', () async {
    var opens = 0;
    late FakeSession first;
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      autoReconnectDelays: const [
        Duration(milliseconds: 5),
        Duration(milliseconds: 5),
        Duration(milliseconds: 5),
      ],
      opener: (host, key, passphrase, onUnknown, onChanged) async {
        opens++;
        if (opens == 1) {
          first = FakeSession();
          return first;
        }
        throw const SshAuthAborted('rate limited');
      },
    );

    await controller.connect(buildHost(), 'KEY');
    first.simulateDrop();
    await _waitUntil(() => opens == 2);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(opens, 2);
    expect(controller.state.phase, ConnectionPhase.failed);
    await controller.disconnect();
  });

  test('a manual disconnect cancels a pending reconnect', () async {
    final sessions = <FakeSession>[];
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      autoReconnectDelays: const [Duration(milliseconds: 30)],
      opener: (host, key, passphrase, onUnknown, onChanged) async {
        final session = FakeSession();
        sessions.add(session);
        return session;
      },
    );

    await controller.connect(buildHost(), 'KEY');
    sessions.single.simulateDrop();
    await controller.disconnect();
    await Future<void>.delayed(const Duration(milliseconds: 90));

    expect(sessions, hasLength(1));
    expect(controller.state.phase, ConnectionPhase.idle);
  });

  test('resume never dials a session that never connected', () async {
    var opens = 0;
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, passphrase, onUnknown, onChanged) async {
        opens++;
        throw const NetworkUnreachable('offline');
      },
    );

    await controller.connect(buildHost(), 'KEY');
    expect(controller.state.phase, ConnectionPhase.failed);

    controller.resumeIfDropped();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(opens, 1);
    controller.dispose();
  });

  test(
    'a hung connect attempt times out and a later connect can proceed',
    () async {
      final hung = Completer<TunnelSession>();
      final late = FakeSession();
      final ready = FakeSession();
      var opens = 0;
      final controller = ConnectionController(
        retryCooldown: Duration.zero,
        connectTimeout: const Duration(milliseconds: 20),
        opener: (host, key, passphrase, onUnknown, onChanged) {
          opens++;
          return opens == 1 ? hung.future : Future.value(ready);
        },
      );

      await controller.connect(buildHost(), 'KEY');
      expect(controller.state.phase, ConnectionPhase.failed);
      expect(controller.state.message, isNotNull);

      hung.complete(late);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(late.isClosed, isTrue, reason: 'late session must not leak');

      await controller.connect(buildHost(), 'KEY');
      expect(controller.state.phase, ConnectionPhase.ready);
      await controller.disconnect();
    },
  );

  test('a keep-alive that never returns is not stacked', () async {
    final session = _HangingKeepAliveSession();
    final controller = ConnectionController(
      retryCooldown: Duration.zero,
      keepAliveInterval: const Duration(milliseconds: 5),
      keepAliveTimeout: const Duration(seconds: 30),
      opener: (host, key, passphrase, onUnknown, onChanged) async => session,
    );

    await controller.connect(buildHost(), 'KEY');
    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(session.hangs, 1);
    await controller.disconnect();
  });

  test(
    'a keep-alive timeout fails immediately when auto reconnect is disabled',
    () async {
      final session = _HangingKeepAliveSession();
      var opens = 0;
      final controller = ConnectionController(
        retryCooldown: Duration.zero,
        autoReconnectDelays: const [],
        keepAliveInterval: const Duration(milliseconds: 5),
        keepAliveTimeout: const Duration(milliseconds: 10),
        opener: (host, key, passphrase, onUnknown, onChanged) async {
          opens++;
          return session;
        },
      );

      await controller.connect(buildHost(), 'KEY');
      await _waitUntil(() => controller.state.phase == ConnectionPhase.failed);

      expect(controller.state.phase, ConnectionPhase.failed);
      expect(opens, 1);
      await controller.disconnect();
    },
  );
}

class _HangingKeepAliveSession extends FakeSession {
  int hangs = 0;

  @override
  Future<void> keepAlive() {
    hangs++;
    return Completer<void>().future;
  }
}
