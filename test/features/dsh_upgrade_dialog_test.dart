import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/data/shell_session.dart';
import 'package:tinydesk/features/workspace/dsh_upgrade_dialog.dart';

import '../support/fake_tunnel_session.dart';

class _ScriptedSession extends FakeTunnelSession {
  _ScriptedSession(this.handler);

  final Future<String> Function(String command) handler;
  final List<String> commands = [];

  @override
  Future<String> runCommand(String command) {
    commands.add(command);
    return handler(command);
  }

  @override
  Future<ShellSession> openShell({int width = 80, int height = 24}) {
    throw UnimplementedError();
  }
}

_ScriptedSession _session({
  required String Function() currentVersion,
  String latestJson = '{"version":"0.4.0-rc.2"}',
  List<String>? commands,
}) {
  return _ScriptedSession((command) async {
    commands?.add(command);
    if (command.contains('command -v dsh')) return '/usr/local/bin/dsh\n';
    if (command.contains('--version')) return '${currentVersion()}\n';
    if (command.contains('registry.npmjs.org')) return latestJson;
    if (command.contains('npm install -g @deepseek-ai/dsh@latest')) return '';
    return '';
  });
}

void main() {
  testWidgets('shows current and latest DeepSeek Harness versions', (
    tester,
  ) async {
    final session = _session(currentVersion: () => '0.1.5-rc.2');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: DshUpgradeDialog(session: session)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('DeepSeek Harness version'), findsOneWidget);
    expect(find.text('0.1.5-rc.2'), findsOneWidget);
    expect(find.text('0.4.0-rc.2'), findsOneWidget);
    final upgrade = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Upgrade'),
    );
    expect(upgrade.onPressed, isNotNull);
  });

  testWidgets('treats equal pre-release versions as up to date', (
    tester,
  ) async {
    final session = _session(currentVersion: () => '0.4.0-rc.2');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: DshUpgradeDialog(session: session)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Already up to date'), findsOneWidget);
    final upgrade = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Upgrade'),
    );
    expect(upgrade.onPressed, isNull);
  });

  testWidgets('upgrades via npm, restarts dsh and shows the new version', (
    tester,
  ) async {
    var current = '0.1.5-rc.2';
    final commands = <String>[];
    final session = _session(currentVersion: () => current, commands: commands);
    var restarted = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DshUpgradeDialog(
            session: session,
            onRestart: () async {
              restarted++;
              current = '0.4.0-rc.2';
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, 'Upgrade'));
    await tester.pumpAndSettle();

    expect(
      commands.any((c) => c.contains('npm install -g @deepseek-ai/dsh@latest')),
      isTrue,
    );
    expect(restarted, 1);
    expect(find.textContaining('Upgrade finished'), findsOneWidget);
    expect(find.text('0.4.0-rc.2'), findsOneWidget);
  });
}
