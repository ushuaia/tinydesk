import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/app_language.dart';
import '../data/host.dart';
import '../opencode/opencode_cli.dart' show CommandRunner, shellQuote;
import '../ssh/tunnel_session.dart';
import 'dsh_cli.dart';

class DshRuntimeException implements Exception {
  const DshRuntimeException(this.message);

  final String message;

  @override
  String toString() => message;
}

class DshNotInstalledException extends DshRuntimeException {
  const DshNotInstalledException() : super('__dsh_not_installed__');

  @override
  String toString() => AppL10n.t.dshNotInstalled;
}

class DshNotRunningException extends DshRuntimeException {
  const DshNotRunningException() : super('__dsh_not_running__');

  @override
  String toString() => AppL10n.t.dshNotRunning;
}

class DshStartFailedException extends DshRuntimeException {
  const DshStartFailedException(this.detail) : super(detail);

  final String detail;

  @override
  String toString() => AppL10n.t.dshStartFailed(detail);
}

/// A running DeepSeek Harness web instance owned by TinyDesk for one host.
class DshWebHandle {
  const DshWebHandle({
    required this.localOrigin,
    required this.tokenUrl,
    required this.remotePort,
    required this.localPort,
  });

  /// Loopback origin the embedded WebView should use.
  final String localOrigin;

  /// Launch URL (token rewritten to [localPort]) that exchanges the process
  /// token for a browser cookie.
  final String tokenUrl;

  final int remotePort;
  final int localPort;
}

class DshInstanceState {
  const DshInstanceState({
    required this.pid,
    required this.port,
    required this.url,
    this.localPort,
  });

  final int pid;
  final int port;
  final String url;

  /// The local forward port the process was started for; a dsh web process is
  /// bound to the authorities passed via `--trusted-host`.
  final int? localPort;

  Map<String, Object?> toJson() => {
    'pid': pid,
    'port': port,
    'url': url,
    'localPort': localPort,
  };

  static DshInstanceState? tryParse(String raw) {
    try {
      final decoded = jsonDecode(raw.trim());
      if (decoded is! Map) return null;
      final pid = decoded['pid'];
      final port = decoded['port'];
      final url = decoded['url'];
      final localPort = decoded['localPort'];
      if (pid is! int || port is! int || url is! String) return null;
      if (pid <= 0 || port <= 0 || url.isEmpty) return null;
      return DshInstanceState(
        pid: pid,
        port: port,
        url: url,
        localPort: localPort is int && localPort > 0 ? localPort : null,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Extracts the tokenised launch URL printed by `dsh web`.
String? parseDshStartupUrl(String output) {
  final clean = output.replaceAll(RegExp(r'\x1B\[[0-?]*[ -/]*[@-~]'), '');
  for (final match in RegExp(r'https?://[^\s]+').allMatches(clean)) {
    var raw = match.group(0)!;
    raw = raw.replaceFirst(RegExp(r'[)\].;]+$'), '');
    final uri = Uri.tryParse(raw);
    if (uri == null) continue;
    final token = uri.queryParameters['token'];
    if (token != null && token.isNotEmpty) return raw;
  }
  return null;
}

/// Rewrites a dsh launch URL to the loopback forward TinyDesk opens locally.
String rewriteDshUrlForLocal(String rawUrl, int localPort) {
  final uri = Uri.parse(rawUrl);
  return uri
      .replace(scheme: 'http', host: '127.0.0.1', port: localPort)
      .toString();
}

class DshClient {
  Future<bool> probe(String baseUrl) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final root = baseUrl.endsWith('/') ? baseUrl : '$baseUrl/';
      final request = await client.getUrl(Uri.parse(root));
      request.followRedirects = false;
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      await response.drain<void>();
      return response.statusCode < 500;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }
}

class DshRuntime {
  const DshRuntime._();

  static const stateFile = r'$HOME/.tinydesk/agent/dsh-web.json';
  static const _logFile = r'$HOME/.tinydesk/agent/dsh-web.log';
  static const _pidFile = r'$HOME/.tinydesk/agent/dsh-web.pid';

  /// Ensures a dsh web instance owned by TinyDesk is running for [host] and
  /// its loopback forward is bound. Reuses a live process from the state file
  /// when it still answers.
  static Future<DshWebHandle> ensure({
    required TunnelSession session,
    required Host host,
    bool? autoStart,
    Duration startupTimeout = const Duration(seconds: 30),
    Duration pollInterval = const Duration(milliseconds: 300),
    DshClient? client,
    Future<bool> Function(String baseUrl)? probe,
    Future<void> Function(TunnelSession session, int localPort, int remotePort)?
    openForward,
    CommandRunner? runCommand,
  }) async {
    final cmd = runCommand ?? session.runCommand;
    final shouldStart = autoStart ?? host.autoStartServer;
    final localPort = host.dshLocalPort;
    final baseUrl = 'http://127.0.0.1:$localPort';
    final probeFn = probe ?? (client ?? DshClient()).probe;
    Future<void> forward(int remotePort) async {
      if (openForward != null) {
        await openForward(session, localPort, remotePort);
        return;
      }
      if (session is AgentForwardSupport) {
        await (session as AgentForwardSupport).openAgentForward(
          localPort: localPort,
          remotePort: remotePort,
        );
      }
    }

    // Reuse our previous process when it is alive and still serving.
    final stateRaw = await cmd('cat "$stateFile" 2>/dev/null || true');
    final previous = DshInstanceState.tryParse(stateRaw);
    if (previous != null) {
      final authorityMatches =
          previous.localPort == null || previous.localPort == localPort;
      final aliveRaw = await cmd(
        'kill -0 ${previous.pid} 2>/dev/null && echo alive || true',
      );
      // Guard against PID reuse after a reboot: only trust the recorded PID
      // when its command line still belongs to dsh.
      final argsRaw = aliveRaw.contains('alive')
          ? await cmd('ps -p ${previous.pid} -o args= 2>/dev/null || true')
          : '';
      final isOurs = argsRaw.toLowerCase().contains('dsh');
      if (aliveRaw.contains('alive') && isOurs) {
        if (authorityMatches) {
          try {
            await forward(previous.port);
            if (await probeFn(baseUrl)) {
              return DshWebHandle(
                localOrigin: baseUrl,
                tokenUrl: rewriteDshUrlForLocal(previous.url, localPort),
                remotePort: previous.port,
                localPort: localPort,
              );
            }
          } catch (_) {}
        }
        if (!shouldStart) throw const DshNotRunningException();
        // Our process is alive but unusable (or bound to another authority):
        // stop it before starting fresh.
        await cmd('kill ${previous.pid} 2>/dev/null || true');
      }
    }

    if (!shouldStart) throw const DshNotRunningException();

    final cli = await resolveDshCli(cmd);
    if (cli == null) throw const DshNotInstalledException();

    final args =
        '--profile web --host 127.0.0.1 --port 0 --no-open '
        '--trusted-host 127.0.0.1:$localPort';
    final cliCommand = cli.command(args);
    final script =
        'mkdir -p "\$HOME/.tinydesk/agent" && '
        'chmod 700 "\$HOME/.tinydesk/agent" && '
        'umask 077 && '
        ': > "$_logFile" && chmod 600 "$_logFile" && '
        'cd "\$HOME" && '
        '(nohup $cliCommand >> "$_logFile" 2>&1 < /dev/null & '
        'echo \$! > "$_pidFile")';
    try {
      await cmd(script);
    } catch (error) {
      throw DshStartFailedException(_oneLine(error.toString()));
    }

    final stopwatch = Stopwatch()..start();
    String log = '';
    String? tokenUrl;
    while (true) {
      log = await cmd('cat "$_logFile" 2>/dev/null || true');
      tokenUrl = parseDshStartupUrl(log);
      if (tokenUrl != null) break;
      if (stopwatch.elapsed >= startupTimeout) break;
      final remaining = startupTimeout - stopwatch.elapsed;
      await Future<void>.delayed(
        pollInterval < remaining ? pollInterval : remaining,
      );
    }
    if (tokenUrl == null) {
      await cmd('kill "\$(cat $_pidFile 2>/dev/null)" 2>/dev/null || true');
      throw DshStartFailedException(_logSummary(log));
    }

    final uri = Uri.parse(tokenUrl);
    final port = uri.port;
    if (port <= 0) {
      throw DshStartFailedException(_logSummary(log));
    }
    final pidRaw = await cmd('cat "$_pidFile" 2>/dev/null || true');
    final pid =
        int.tryParse(RegExp(r'\d+').firstMatch(pidRaw)?.group(0) ?? '') ?? 0;
    final json = jsonEncode(
      DshInstanceState(
        pid: pid,
        port: port,
        url: tokenUrl,
        localPort: localPort,
      ).toJson(),
    );
    await cmd(
      'printf %s ${shellQuote(json)} > "$stateFile" && chmod 600 "$stateFile"',
    );

    try {
      await forward(port);
    } catch (error) {
      throw DshStartFailedException(_oneLine(error.toString()));
    }
    var online = false;
    for (var attempt = 0; attempt < 10; attempt++) {
      if (await probeFn(baseUrl)) {
        online = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    if (!online) {
      throw DshStartFailedException(AppL10n.t.connectionNotReady);
    }
    return DshWebHandle(
      localOrigin: baseUrl,
      tokenUrl: rewriteDshUrlForLocal(tokenUrl, localPort),
      remotePort: port,
      localPort: localPort,
    );
  }

  /// Stops the dsh web process previously started by TinyDesk (only when the
  /// recorded PID still belongs to dsh) and clears its state file.
  static Future<void> stopOwned(
    TunnelSession session, {
    CommandRunner? runCommand,
  }) async {
    final cmd = runCommand ?? session.runCommand;
    final stateRaw = await cmd('cat "$stateFile" 2>/dev/null || true');
    final state = DshInstanceState.tryParse(stateRaw);
    if (state != null) {
      final argsRaw = await cmd(
        'ps -p ${state.pid} -o args= 2>/dev/null || true',
      );
      if (argsRaw.toLowerCase().contains('dsh')) {
        await cmd('kill ${state.pid} 2>/dev/null || true');
      }
    }
    await cmd('rm -f "$stateFile" "$_pidFile" 2>/dev/null || true');
  }

  static String _oneLine(String text) =>
      text.replaceAll(RegExp(r'\s+'), ' ').trim();

  static String _logSummary(String log) {
    final lines = const LineSplitter()
        .convert(log)
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (lines.isEmpty) return 'no output from dsh web';
    final tail = lines.length > 3
        ? lines.sublist(lines.length - 3).join(' | ')
        : lines.join(' | ');
    return tail.length > 300 ? tail.substring(tail.length - 300) : tail;
  }
}
