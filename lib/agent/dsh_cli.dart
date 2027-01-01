import 'dart:convert';

import '../opencode/opencode_cli.dart';

/// Resolved DeepSeek Harness CLI on the host.
///
/// Same resolution strategy as opencode: SSH exec runs without a login shell,
/// so try login shells first and then well-known install paths. Commands use
/// the login shell that found the binary because npm-installed builds are
/// `#!/usr/bin/env node` shims that need the same PATH to find Node.
class DshCli {
  const DshCli({required this.executable, this.loginShell});

  final String executable;
  final String? loginShell;

  String shellCommand(String direct) {
    final shell = loginShell;
    if (shell == null) return direct;
    return '$shell -lc ${shellQuote(direct)}';
  }

  /// Runs an arbitrary command through the login shell so npm/pnpm/bun tools
  /// are on PATH even when the SSH exec environment is minimal.
  String loginShellCommand(String direct) {
    final shell = loginShell ?? 'sh';
    return '$shell -lc ${shellQuote(direct)}';
  }

  String command(String arguments) =>
      shellCommand('${shellQuote(executable)} $arguments');
}

const _loginShells = ['bash', 'zsh', 'sh'];

const _candidateScript = r'''
for p in "$HOME/.npm-global/bin/dsh" "$HOME/.local/bin/dsh" "$HOME/.volta/bin/dsh" "$HOME/.bun/bin/dsh" "$HOME/.dsh/bin/dsh" "$HOME"/.nvm/versions/node/*/bin/dsh "/usr/local/bin/dsh" "/opt/homebrew/bin/dsh"; do
  if [ -x "$p" ]; then echo "$p"; break; fi
done
exit 0
''';

/// Locates the dsh executable on the host (or this machine when used with
/// [LocalSession.runCommand]).
Future<DshCli?> resolveDshCli(CommandRunner run) async {
  for (final shell in _loginShells) {
    final output = await _tryRun(
      run,
      "$shell -lc 'command -v dsh' 2>/dev/null; exit 0",
    );
    final path = _lastExecutableLine(output);
    if (path != null) {
      return DshCli(executable: path, loginShell: shell);
    }
  }

  final output = await _tryRun(run, _candidateScript);
  final path = _lastExecutableLine(output);
  if (path != null) return DshCli(executable: path);

  return null;
}

Future<String> _tryRun(CommandRunner run, String command) async {
  try {
    return await run(command);
  } catch (_) {
    return '';
  }
}

String? _lastExecutableLine(String output) {
  for (final line in const LineSplitter().convert(output).reversed) {
    final value = line.trim();
    if (value.isEmpty) continue;
    if (value.endsWith('/dsh') || value == 'dsh') return value;
  }
  return null;
}

final _versionPattern = RegExp(r'(\d+\.\d+\.\d+(?:[-+][\w.\-]+)?)');

/// Extracts a version such as `0.3.0-rc.4` from `dsh --version` output.
/// Returns null when nothing parses so shell errors never look like a version.
String? parseDshVersion(String raw) {
  for (final line in const LineSplitter().convert(raw).reversed) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    if (!trimmed.toLowerCase().contains('dsh')) continue;
    final match = _versionPattern.firstMatch(trimmed);
    if (match != null) return match.group(1);
  }
  final matches = _versionPattern.allMatches(raw);
  if (matches.isEmpty) return null;
  return matches.last.group(1);
}
