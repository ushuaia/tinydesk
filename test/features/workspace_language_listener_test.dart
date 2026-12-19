import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/core/app_language.dart';
import 'package:tinydesk/data/host.dart';
import 'package:tinydesk/data/host_repository.dart';
import 'package:tinydesk/data/host_store.dart';
import 'package:tinydesk/data/private_key_store.dart';
import 'package:tinydesk/features/workspace/workspace_screen.dart';
import 'package:tinydesk/session/app_session_manager.dart';

class _SpyLanguage extends AppLanguageController {
  int added = 0;
  int removed = 0;

  @override
  void addListener(VoidCallback listener) {
    added++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    removed++;
    super.removeListener(listener);
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('host workspace views release their language listener', (
    tester,
  ) async {
    final manager = AppSessionManager(backgroundTasks: false);
    addTearDown(manager.dispose);
    const host = Host(
      id: 'h1',
      name: 'h1',
      host: '10.0.0.2',
      port: 22,
      username: 'u',
      remotePort: 49374,
      localPort: 49375,
      autoStartServer: false,
    );
    await manager.openHost(host, 'KEY', connect: false, persist: false);

    final language = _SpyLanguage();
    final before = language.added;
    await tester.pumpWidget(
      MaterialApp(
        home: WorkspaceScreen(
          session: manager,
          language: language,
          repository: HostRepository(SharedPreferencesHostStore()),
          keyStore: PrivateKeyStore(),
        ),
      ),
    );
    await tester.pump();
    final byView = language.added - before;
    expect(byView, greaterThan(0));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(language.removed, byView);
  });
}
