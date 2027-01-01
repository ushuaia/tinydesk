import 'dart:async';

import '../core/app_language.dart';

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_pty/flutter_pty.dart';

import 'host.dart';
import 'local_directory.dart';
import 'remote_file.dart';
import 'shell_session.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_errors.dart';
import '../ssh/tunnel_session.dart';

/// Locates the opencode executable on this machine.
///
/// Uses the user's login shell (which applies the real PATH from
/// .zshrc/.bashrc) plus an absolute-path candidate list, because `Process.run`
/// inside a sandboxed app does not inherit the user's shell PATH.
///
/// The global npm install removes and recreates its bin link while upgrading,
/// so callers can pass [attempts] and [retryDelay] to wait out that window.
Future<String?> resolveLocalOpencodeBinary(
  Future<ProcessResult> Function(String executable, List<String> arguments)
  runProcess, {
  String? home,
  int attempts = 1,
  Duration retryDelay = Duration.zero,
}) async {
  final resolvedHome = home ?? Platform.environment['HOME'] ?? '';
  for (var attempt = 0; attempt < attempts; attempt++) {
    final binary = await _locateOpencodeBinary(runProcess, resolvedHome);
    if (binary != null) return binary;
    if (attempt + 1 < attempts) await Future<void>.delayed(retryDelay);
  }
  return null;
}

Future<String?> _locateOpencodeBinary(
  Future<ProcessResult> Function(String executable, List<String> arguments)
  runProcess,
  String home,
) async {
  // 1. Ask the login shell — most reliable when PATH is customised.
  for (final shell in const ['/bin/zsh', '/bin/bash']) {
    if (!File(shell).existsSync()) continue;
    try {
      final result = await runProcess(shell, [
        '-lc',
        'command -v opencode',
      ]).timeout(const Duration(seconds: 15));
      if (result.exitCode == 0) {
        final out = result.stdout.toString().trim();
        if (out.isNotEmpty) return out.split('\n').last.trim();
      }
    } catch (_) {}
  }
  // 2. Fall back to absolute-path candidates. The npm package binary is
  // listed too: the bin symlink may be missing while the package exists.
  final candidates = [
    'opencode',
    '$home/.opencode/bin/opencode',
    '$home/.local/bin/opencode',
    '$home/.npm-global/bin/opencode',
    '$home/.npm-global/lib/node_modules/@opencode/cli/bin/opencode.exe',
    '$home/.bun/bin/opencode',
    '/opt/homebrew/bin/opencode',
    '/usr/local/bin/opencode',
  ];
  for (final candidate in candidates) {
    try {
      final result = await runProcess('/bin/sh', [
        '-c',
        'command -v "$candidate" 2>/dev/null',
      ]);
      if (result.exitCode == 0) {
        final out = result.stdout.toString().trim();
        if (out.isNotEmpty) return out.split('\n').last.trim();
      }
    } catch (_) {}
  }
  return null;
}

/// A [TunnelSession] backed by local file IO and the locally running
/// opencode binary — no SSH involved.
///
/// To keep the per-host cookie isolation intact the workspace always talks to
/// `127.0.0.1:<host.localPort>`, exactly like an SSH host. [LocalSession] binds
/// a tiny loopback forwarder on that port and relays every connection to the
/// real opencode HTTP service port discovered on this machine.
class LocalSession implements TunnelSession, OpencodeHostSupport {
  LocalSession._(this._host);

  final Host _host;
  final OpencodeClient _opencode = OpencodeClient();
  final Map<int, ServerSocket> _forwards = {};
  final Map<int, int> _forwardServicePorts = {};

  /// Accepted relay sockets (client <-> service); destroyed on [close].
  final Set<Socket> _relays = {};
  final Completer<void> _closed = Completer<void>();

  /// Opens a raw local host session. Agent backends start their own service
  /// and call [openAgentForward] to bind their loopback forwarder.
  static Future<LocalSession> open(Host host) async {
    return LocalSession._(host);
  }

  @override
  Future<int?> findOpencodePort() => _detectServerPort();

  @override
  Future<void> startOpencodeService() async {
    final result = await _runOpencode(['service', 'start']);
    final trimmed = result.trim();
    if (!trimmed.contains('http://') && !trimmed.contains('https://')) {
      throw ServiceStartFailed(AppL10n.t.localServiceStartFailed(trimmed));
    }
  }

  @override
  Future<void> openAgentForward({
    required int localPort,
    required int remotePort,
  }) async {
    if (_forwards.containsKey(localPort)) {
      if (_forwardServicePorts[localPort] == remotePort) return;
      final old = _forwards.remove(localPort);
      _forwardServicePorts.remove(localPort);
      if (old != null) {
        try {
          await old.close();
        } catch (_) {}
      }
    }
    await _startForward(localPort, remotePort);
  }

  /// Resolves the opencode binary on this machine. `opencode upgrade` removes
  /// and recreates the CLI for a few seconds, so retry briefly before giving
  /// up: a lookup during that window would otherwise fail the whole connect.
  Future<String?> _findBinary() => resolveLocalOpencodeBinary(
    Process.run,
    attempts: 3,
    retryDelay: const Duration(seconds: 1),
  );

  /// Probes the well-known opencode ports on the loopback. `localPort` is
  /// skipped: that port belongs to this session's own forwarder.
  Future<int?> _detectServerPort() async {
    for (final port in const [49374, 4096, 3000, 8080, 19001]) {
      if (port == _host.localPort) continue;
      if (await _portAlive(port)) return port;
    }
    return null;
  }

  Future<bool> _portAlive(int port) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/api/info'),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      await response.drain<void>();
      return response.statusCode == 200 || response.statusCode == 401;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _startForward(int localPort, int servicePort) async {
    final server = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      localPort,
    );
    server.listen(
      (client) {
        if (_closed.isCompleted) {
          client.destroy();
          return;
        }
        _relays.add(client);
        Socket.connect(InternetAddress.loopbackIPv4, servicePort)
            .then((remote) {
              if (_closed.isCompleted) {
                _relays.remove(client);
                client.destroy();
                remote.destroy();
                return;
              }
              _relays.add(remote);
              // Bidirectional relay with explicit teardown on either side
              // resetting or finishing. Stream.pipe alone leaves the peer open
              // and raises uncaught SocketExceptions when the server closes an
              // idle keep-alive connection.
              var closed = false;
              void closeBoth() {
                if (closed) return;
                closed = true;
                _relays.remove(client);
                _relays.remove(remote);
                try {
                  client.destroy();
                } catch (_) {}
                try {
                  remote.destroy();
                } catch (_) {}
              }

              // Socket errors also surface asynchronously on `done`; capture
              // them so a peer reset never becomes an unhandled exception.
              unawaited(client.done.catchError((_) {}));
              unawaited(remote.done.catchError((_) {}));

              // Proper TCP relay: half-close the write side instead of tearing
              // the whole socket down, otherwise an HTTP client that finishes
              // its request (FIN) loses the response and the WebView reports a
              // reset connection.
              client.listen(
                (data) {
                  try {
                    remote.add(data);
                  } catch (_) {
                    closeBoth();
                  }
                },
                onError: (_) => closeBoth(),
                onDone: () {
                  // Request finished; keep reading the response.
                  unawaited(remote.close().catchError((_) {}));
                },
                cancelOnError: true,
              );
              remote.listen(
                (data) {
                  try {
                    client.add(data);
                  } catch (_) {
                    closeBoth();
                  }
                },
                onError: (_) => closeBoth(),
                onDone: () {
                  unawaited(client.close().catchError((_) {}));
                  closeBoth();
                },
                cancelOnError: true,
              );
            })
            .catchError((_) {
              _relays.remove(client);
              client.destroy();
            });
      },
      onError: (Object _) {
        if (!_closed.isCompleted) _closed.complete();
      },
      onDone: () {
        if (!_closed.isCompleted) _closed.complete();
      },
      cancelOnError: false,
    );
    _forwards[localPort] = server;
    _forwardServicePorts[localPort] = servicePort;
  }

  @override
  Future<ServerStatus> probe(String baseUrl) => _opencode.probe(baseUrl);

  @override
  Future<String> createPairLink(String localBaseUrl) async {
    final pairResult = await _runOpencode(['pair', '--url', localBaseUrl]);
    final url = parsePairUrl(pairResult);
    if (url == null) {
      throw PairingFailed(AppL10n.t.parsePairFailedRaw(pairResult));
    }
    return url;
  }

  @override
  Future<void> startService() => startOpencodeService();

  Future<String> _runOpencode(List<String> args) async {
    final binary = await _findBinary();
    if (binary == null) {
      throw OpencodeNotInstalled(AppL10n.t.localOpencodeMissing);
    }
    var result = await Process.run(
      binary,
      args,
    ).timeout(const Duration(seconds: 30));
    if (result.exitCode != 0) {
      final err = result.stderr.toString().trim();
      throw PairingFailed(err.isEmpty ? AppL10n.t.opencodeCommandFailed : err);
    }
    return result.stdout.toString();
  }

  @override
  Future<List<RemoteFile>> listDirectory(String path) =>
      listLocalDirectory(path);

  @override
  Future<String> readText(String path) => File(path).readAsString();

  @override
  Future<Uint8List> readBytes(String path) => File(path).readAsBytes();

  @override
  Future<Uint8List> readHead(String path, int length) async {
    final file = await File(path).open();
    try {
      return await file.read(length);
    } finally {
      await file.close();
    }
  }

  @override
  Future<void> writeText(String path, String content) =>
      File(path).writeAsString(content);

  @override
  Future<String> runCommand(String command) async {
    // Package-manager upgrades can take a few minutes; ordinary host
    // commands stay on the short timeout so a stuck command fails quickly.
    final longRunning =
        command.contains('npm install') ||
        command.contains('pnpm add') ||
        command.contains('bun add') ||
        (command.contains('opencode') && command.contains('upgrade'));
    final result = await Process.run('/bin/sh', [
      '-c',
      command,
    ]).timeout(
      longRunning ? const Duration(minutes: 5) : const Duration(seconds: 15),
    );
    if (result.exitCode != 0) {
      throw TunnelCommandException(
        command,
        exitCode: result.exitCode,
        stderr: result.stderr.toString(),
      );
    }
    return result.stdout.toString();
  }

  @override
  Future<void> delete(String path) async {
    final type = FileSystemEntity.typeSync(path);
    if (type == FileSystemEntityType.directory) {
      await Directory(path).delete(recursive: true);
    } else {
      await File(path).delete();
    }
  }

  @override
  Future<void> createDirectory(String path) async {
    await Directory(path).create(recursive: true);
  }

  @override
  Future<void> downloadFile(String remotePath, File destination) async {
    final parent = destination.parent;
    if (!await parent.exists()) await parent.create(recursive: true);
    await File(remotePath).copy(destination.path);
  }

  @override
  Future<DateTime?> statModified(String path) async {
    try {
      final stat = FileStat.statSync(path);
      if (stat.type == FileSystemEntityType.notFound) return null;
      return stat.modified;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String> homeDirectory() async {
    return Platform.environment['HOME'] ?? '/';
  }

  @override
  Future<ShellSession> openShell({int width = 80, int height = 24}) async {
    final shellPath = Platform.environment['SHELL'] ?? '/bin/zsh';
    final home = Platform.environment['HOME'];
    final pty = Pty.start(
      shellPath,
      arguments: const ['-l'],
      workingDirectory: home,
      rows: height,
      columns: width,
    );
    return LocalShellSession(pty);
  }

  @override
  Future<void> keepAlive() async {}

  @override
  Future<void> close() async {
    final servers = _forwards.values.toList();
    _forwards.clear();
    _forwardServicePorts.clear();
    for (final server in servers) {
      try {
        await server.close();
      } catch (_) {}
    }
    for (final socket in _relays.toList()) {
      try {
        socket.destroy();
      } catch (_) {}
    }
    _relays.clear();
    if (!_closed.isCompleted) _closed.complete();
  }

  @override
  Future<void> get closed => _closed.future;
}
