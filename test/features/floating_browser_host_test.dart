import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/core/connection_controller.dart';
import 'package:tinydesk/data/host.dart';
import 'package:tinydesk/features/browser/floating_browser_host.dart';
import 'package:tinydesk/features/browser/site_browser_page.dart';
import 'package:tinydesk/session/app_session_manager.dart';
import 'package:tinydesk/session/browser_controller.dart';
import 'package:tinydesk/session/host_session.dart';

class _SessionManager extends AppSessionManager {
  _SessionManager(this.controller, this.session)
    : super(backgroundTasks: false) {
    controller.addListener(notifyListeners);
  }

  final BrowserController controller;
  final HostSession session;

  @override
  BrowserController? get browser => controller;

  @override
  List<HostSession> get sessions => [session];

  @override
  HostSession? get activeSession => session;

  @override
  void showBrowser() => controller.show();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('minimizing keeps the browser page state alive', (tester) async {
    final host = Host(
      id: 'h1',
      name: 'dev',
      host: '10.0.0.2',
      port: 22,
      username: 'u',
      remotePort: 49374,
      localPort: 49375,
      autoStartServer: false,
    );
    final session = HostSession(
      host: host,
      connection: ConnectionController(),
      privateKey: '',
    );
    final controller = session.browser..show();
    final manager = _SessionManager(controller, session);
    addTearDown(manager.dispose);
    addTearDown(session.connection.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Stack(children: [FloatingBrowserHost(manager: manager)]),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(SiteBrowserPage), findsOneWidget);

    // The page is wired to the host's connection so a refresh can reconnect.
    final page = tester.widget<SiteBrowserPage>(find.byType(SiteBrowserPage));
    expect(page.connection, same(session.connection));
    expect(page.onReconnect, isNotNull);

    // Minimize to the ball: the page subtree must stay mounted (offstage) so
    // the open site and its forward survive the round trip.
    controller.minimize();
    await tester.pump();
    // One 🌐 on the ball + one in the (offstage) page header.
    expect(find.byIcon(Icons.public, skipOffstage: false), findsNWidgets(2));
    expect(find.byType(SiteBrowserPage, skipOffstage: false), findsOneWidget);
  });

  testWidgets('an unsaved ball rests at the default corner', (tester) async {
    const host = Host(
      id: 'h1',
      name: 'dev',
      host: '10.0.0.2',
      port: 22,
      username: 'u',
      remotePort: 49374,
      localPort: 49375,
      autoStartServer: false,
    );
    final session = HostSession(
      host: host,
      connection: ConnectionController(),
      privateKey: '',
    );
    final controller = session.browser
      ..show()
      ..minimize();
    final manager = _SessionManager(controller, session);
    addTearDown(manager.dispose);
    addTearDown(session.connection.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Stack(children: [FloatingBrowserHost(manager: manager)]),
      ),
    );
    await tester.pumpAndSettle();

    // The hidden window keeps its header mounted (maintainSize), so the last
    // icon is the ball.
    final center = tester.getCenter(find.byIcon(Icons.public).last);
    expect(center.dx, closeTo(800 - 12 - 28, 0.01));
    expect(center.dy, closeTo(600 * 0.58 + 28, 0.01));
  });
}
