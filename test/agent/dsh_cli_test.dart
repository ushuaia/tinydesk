import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/agent/dsh_cli.dart';

void main() {
  group('parseDshVersion', () {
    test('reads a version from dsh output', () {
      expect(parseDshVersion('dsh 0.3.0-rc.4\n'), '0.3.0-rc.4');
    });

    test('reads a bare version', () {
      expect(parseDshVersion('0.3.0'), '0.3.0');
    });

    test('ignores shell errors', () {
      expect(parseDshVersion('bash: line 1: dsh: command not found\n'), isNull);
      expect(parseDshVersion(''), isNull);
    });
  });

  group('resolveDshCli', () {
    test('prefers the login shell result', () async {
      final cli = await resolveDshCli((command) async {
        if (command.contains('bash -lc') && command.contains('command -v')) {
          return '/home/u/.local/bin/dsh\n';
        }
        return '';
      });
      expect(cli, isNotNull);
      expect(cli!.executable, '/home/u/.local/bin/dsh');
      expect(cli.loginShell, 'bash');
      final command = cli.command('--version');
      expect(command, startsWith('bash -lc '));
      expect(command, contains('/home/u/.local/bin/dsh'));
      expect(command, contains('--version'));
    });

    test('falls back to known install paths', () async {
      final cli = await resolveDshCli((command) async {
        if (command.contains('/usr/local/bin/dsh')) {
          return '/usr/local/bin/dsh\n';
        }
        return '';
      });
      expect(cli, isNotNull);
      expect(cli!.executable, '/usr/local/bin/dsh');
      expect(cli.loginShell, isNull);
    });

    test('returns null when dsh is not installed', () async {
      final cli = await resolveDshCli((command) async => '');
      expect(cli, isNull);
    });
  });
}
