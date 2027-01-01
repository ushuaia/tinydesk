import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/agent/dsh_runtime.dart';
import 'package:tinydesk/data/host.dart';

import '../support/fake_tunnel_session.dart';

Host _host({int localPort = 49375, bool autoStart = true}) => Host(
  id: 'h1',
  name: 'dev',
  host: '10.0.0.2',
  port: 22,
  username: 'me',
  remotePort: 49374,
  localPort: localPort,
  autoStartServer: autoStart,
);

void main() {
  test('parseDshStartupUrl extracts the tokenised URL', () {
    final url = parseDshStartupUrl(
      '\x1B[2mdsh web:\x1B[0m http://127.0.0.1:3080/?token=abc-123.\n',
    );
    expect(url, 'http://127.0.0.1:3080/?token=abc-123');
    expect(parseDshStartupUrl('dsh web: http://127.0.0.1:3080/\n'), isNull);
  });

  test('rewriteDshUrlForLocal keeps the token and uses the local port', () {
    expect(
      rewriteDshUrlForLocal('http://127.0.0.1:3080/?token=t0k', 50375),
      'http://127.0.0.1:50375/?token=t0k',
    );
  });

  test('DshInstanceState roundtrips and rejects invalid payloads', () {
    const state = DshInstanceState(
      pid: 42,
      port: 3080,
      url: 'http://127.0.0.1:3080/?token=abc',
      localPort: 50375,
    );
    final parsed = DshInstanceState.tryParse(
      '{"pid":42,"port":3080,"url":"http://127.0.0.1:3080/?token=abc","localPort":50375}',
    );
    expect(parsed!.pid, state.pid);
    expect(parsed.port, state.port);
    expect(parsed.url, state.url);
    expect(parsed.localPort, 50375);
    expect(DshInstanceState.tryParse('not json'), isNull);
    expect(DshInstanceState.tryParse('{"pid":0,"port":1,"url":"x"}'), isNull);
  });

  test('ensure starts dsh, parses the token URL and saves state', () async {
    final host = _host();
    final commands = <String>[];
    final forwarded = <(int, int)>[];
    final session = FakeTunnelSession();
    final handle = await DshRuntime.ensure(
      session: session,
      host: host,
      runCommand: (command) async {
        commands.add(command);
        if (command.startsWith('cat "\$HOME/.tinydesk/agent/dsh-web.json"')) {
          return '';
        }
        if (command.contains('command -v dsh')) {
          return '/usr/local/bin/dsh\n';
        }
        if (command.contains('cat "\$HOME/.tinydesk/agent/dsh-web.log"')) {
          return 'dsh web: http://127.0.0.1:3080/?token=tok\n';
        }
        if (command.contains('cat "\$HOME/.tinydesk/agent/dsh-web.pid"')) {
          return '4321\n';
        }
        return '';
      },
      openForward: (_, localPort, remotePort) async {
        forwarded.add((localPort, remotePort));
      },
      probe: (_) async => true,
    );

    expect(handle.localOrigin, 'http://127.0.0.1:${host.dshLocalPort}');
    expect(handle.tokenUrl, 'http://127.0.0.1:${host.dshLocalPort}/?token=tok');
    expect(handle.remotePort, 3080);
    expect(handle.localPort, host.dshLocalPort);
    expect(forwarded, [(host.dshLocalPort, 3080)]);

    final launch = commands.firstWhere((c) => c.contains('nohup'));
    expect(launch, contains('--profile web'));
    expect(launch, contains('--host 127.0.0.1'));
    expect(launch, contains('--port 0'));
    expect(launch, contains('--no-open'));
    expect(launch, contains('--trusted-host 127.0.0.1:${host.dshLocalPort}'));
    expect(launch, contains('umask 077'));

    final stateWrite = commands.lastWhere((c) => c.contains('chmod 600'));
    expect(stateWrite, contains('"pid":4321'));
    expect(stateWrite, contains('"port":3080'));
    expect(stateWrite, contains('"localPort":${host.dshLocalPort}'));
  });

  test('ensure reuses an alive process for the same authority', () async {
    final host = _host();
    final forwarded = <(int, int)>[];
    final commands = <String>[];
    final stateJson =
        '{"pid":99,"port":3080,"url":"http://127.0.0.1:3080/?token=old","localPort":${host.dshLocalPort}}';
    final handle = await DshRuntime.ensure(
      session: FakeTunnelSession(),
      host: host,
      runCommand: (command) async {
        commands.add(command);
        if (command.startsWith('cat "\$HOME/.tinydesk/agent/dsh-web.json"')) {
          return stateJson;
        }
        if (command.startsWith('kill -0 99')) return 'alive\n';
        if (command.startsWith('ps -p 99')) {
          return 'node /usr/local/bin/dsh --profile web\n';
        }
        return '';
      },
      openForward: (_, localPort, remotePort) async {
        forwarded.add((localPort, remotePort));
      },
      probe: (_) async => true,
    );

    expect(handle.tokenUrl, 'http://127.0.0.1:${host.dshLocalPort}/?token=old');
    expect(forwarded, [(host.dshLocalPort, 3080)]);
    expect(commands.any((c) => c.contains('nohup')), isFalse);
  });

  test('ensure restarts a process bound to another authority', () async {
    final host = _host();
    final commands = <String>[];
    final handle = await DshRuntime.ensure(
      session: FakeTunnelSession(),
      host: host,
      runCommand: (command) async {
        commands.add(command);
        if (command.startsWith('cat "\$HOME/.tinydesk/agent/dsh-web.json"')) {
          return '{"pid":99,"port":3080,"url":"http://127.0.0.1:3080/?token=old","localPort":1111}';
        }
        if (command.startsWith('kill -0 99')) return 'alive\n';
        if (command.startsWith('ps -p 99')) {
          return 'node /usr/local/bin/dsh --profile web\n';
        }
        if (command.contains('command -v dsh')) return '/usr/local/bin/dsh\n';
        if (command.contains('cat "\$HOME/.tinydesk/agent/dsh-web.log"')) {
          return 'dsh web: http://127.0.0.1:3090/?token=new\n';
        }
        if (command.contains('cat "\$HOME/.tinydesk/agent/dsh-web.pid"')) {
          return '77\n';
        }
        return '';
      },
      openForward: (_, _, _) async {},
      probe: (_) async => true,
    );

    expect(commands.any((c) => c.contains('kill 99')), isTrue);
    expect(commands.any((c) => c.contains('nohup')), isTrue);
    expect(handle.remotePort, 3090);
  });

  test('ensure never kills a recycled PID that is not dsh', () async {
    final commands = <String>[];
    await DshRuntime.ensure(
      session: FakeTunnelSession(),
      host: _host(),
      runCommand: (command) async {
        commands.add(command);
        if (command.startsWith('cat "\$HOME/.tinydesk/agent/dsh-web.json"')) {
          return '{"pid":99,"port":3080,"url":"http://127.0.0.1:3080/?token=old","localPort":${_host().dshLocalPort}}';
        }
        if (command.startsWith('kill -0 99')) return 'alive\n';
        if (command.startsWith('ps -p 99')) return 'nginx: worker process\n';
        if (command.contains('command -v dsh')) return '/usr/local/bin/dsh';
        if (command.contains('dsh-web.log')) {
          return 'dsh web: http://127.0.0.1:3081/?token=new';
        }
        if (command.contains('dsh-web.pid')) return '88';
        return '';
      },
      openForward: (_, _, _) async {},
      probe: (_) async => true,
    );
    expect(commands.any((c) => c.contains('kill 99')), isFalse);
    expect(commands.any((c) => c.contains('nohup')), isTrue);
  });

  test('stopOwned kills only a verified dsh PID and clears state', () async {
    final commands = <String>[];
    await DshRuntime.stopOwned(
      FakeTunnelSession(),
      runCommand: (command) async {
        commands.add(command);
        if (command.contains('dsh-web.json')) {
          return '{"pid":99,"port":3080,"url":"http://127.0.0.1:3080/?token=x","localPort":50377}';
        }
        if (command.startsWith('ps -p 99')) {
          return 'node /usr/local/bin/dsh --profile web\n';
        }
        return '';
      },
    );
    expect(commands.any((c) => c.contains('kill 99')), isTrue);
    expect(commands.any((c) => c.contains('rm -f')), isTrue);
  });

  test('stopOwned does not kill a recycled non-dsh PID', () async {
    final commands = <String>[];
    await DshRuntime.stopOwned(
      FakeTunnelSession(),
      runCommand: (command) async {
        commands.add(command);
        if (command.contains('dsh-web.json')) {
          return '{"pid":99,"port":3080,"url":"http://127.0.0.1:3080/?token=x","localPort":50377}';
        }
        if (command.startsWith('ps -p 99')) return 'nginx: worker process\n';
        return '';
      },
    );
    expect(commands.any((c) => c.contains('kill 99')), isFalse);
    expect(commands.any((c) => c.contains('rm -f')), isTrue);
  });

  test('ensure reports when dsh is not installed', () async {
    await expectLater(
      DshRuntime.ensure(
        session: FakeTunnelSession(),
        host: _host(),
        runCommand: (command) async => '',
        openForward: (_, _, _) async {},
        probe: (_) async => true,
      ),
      throwsA(isA<DshNotInstalledException>()),
    );
  });

  test('ensure respects disabled auto-start', () async {
    await expectLater(
      DshRuntime.ensure(
        session: FakeTunnelSession(),
        host: _host(autoStart: false),
        runCommand: (command) async => '',
        openForward: (_, _, _) async {},
        probe: (_) async => true,
      ),
      throwsA(isA<DshNotRunningException>()),
    );
  });

  test('ensure surfaces a startup timeout with log detail', () async {
    final commands = <String>[];
    await expectLater(
      DshRuntime.ensure(
        session: FakeTunnelSession(),
        host: _host(),
        startupTimeout: const Duration(milliseconds: 20),
        pollInterval: const Duration(milliseconds: 5),
        runCommand: (command) async {
          commands.add(command);
          if (command.contains('command -v dsh')) return '/usr/local/bin/dsh';
          if (command.contains('dsh-web.log')) return 'Node version too old';
          return '';
        },
        openForward: (_, _, _) async {},
        probe: (_) async => true,
      ),
      throwsA(isA<DshStartFailedException>()),
    );
    expect(commands.any((c) => c.contains('kill')), isTrue);
  });
}
