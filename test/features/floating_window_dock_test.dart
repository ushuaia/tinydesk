import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/data/host.dart';
import 'package:tinydesk/features/workspace/floating_dock.dart';
import 'package:tinydesk/session/app_session_manager.dart';

const _host = Host(
  id: 'h1',
  name: 'dev',
  host: '127.0.0.1',
  port: 22,
  username: 'u',
  remotePort: 49374,
  localPort: 49375,
  autoStartServer: false,
);

Future<AppSessionManager> _openManager() async {
  final manager = AppSessionManager(backgroundTasks: false);
  await manager.openHost(_host, '', connect: false, persist: false);
  addTearDown(manager.dispose);
  return manager;
}

Widget _dock(AppSessionManager manager) => MaterialApp(
  home: Scaffold(
    body: Stack(children: [FloatingWindowDock(manager: manager)]),
  ),
);

Finder _icon(String id) => find.byKey(ValueKey('floating-dock-$id'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('resolveFloatingDockLayout', () {
    test('a single icon keeps its dropped vertical position', () {
      final ys = resolveFloatingDockLayout(
        ids: const ['files'],
        desiredY: const {'files': 300},
        top: 12,
        bottom: 532,
      );
      expect(ys, {'files': 300});
    });

    test('overlapping icons are pushed apart vertically', () {
      final ys = resolveFloatingDockLayout(
        ids: const ['browser', 'files'],
        desiredY: const {'browser': 200, 'files': 200},
        top: 12,
        bottom: 532,
      );
      expect(ys['browser'], 200);
      expect(ys['files'], 200 + 56 + 12);
    });

    test('a stack near the bottom moves up while keeping the gap', () {
      final ys = resolveFloatingDockLayout(
        ids: const ['browser', 'files'],
        desiredY: const {'browser': 500, 'files': 520},
        top: 12,
        bottom: 532,
      );
      expect(ys['files'], 532);
      expect(ys['browser'], 532 - 56 - 12);
    });

    test('positions are clamped to the safe vertical range', () {
      final ys = resolveFloatingDockLayout(
        ids: const ['browser', 'files'],
        desiredY: const {'browser': -100, 'files': 9999},
        top: 40,
        bottom: 500,
      );
      expect(ys['browser'], 40);
      expect(ys['files'], 500);
    });
  });

  group('dock position persistence', () {
    test('round-trips the saved y', () async {
      expect(await loadFloatingDockY('browser'), isNull);
      await saveFloatingDockY('browser', 234);
      expect(await loadFloatingDockY('browser'), 234);
    });

    test('falls back to the old ball y coordinate', () async {
      SharedPreferences.setMockInitialValues({
        'browser.ball.x': 1500.0,
        'browser.ball.y': 222.0,
      });
      expect(await loadFloatingDockY('browser'), 222);
    });
  });

  testWidgets('minimized pages line up on the right without overlapping', (
    tester,
  ) async {
    final manager = await _openManager();
    final session = manager.activeSession!;
    session.browser.show();
    session.browser.minimize();
    session.fileBrowser.show();
    session.fileBrowser.minimize();
    session.todo.show();
    session.todo.minimize();
    session.terminal.visible = true;
    session.terminal.expanded = false;

    await tester.pumpWidget(_dock(manager));
    await tester.pumpAndSettle();

    final ids = ['browser', 'files', 'terminal', 'todo'];
    final rects = <Rect>[];
    for (final id in ids) {
      final finder = _icon(id);
      expect(finder, findsOneWidget, reason: 'missing dock icon $id');
      final rect = tester.getRect(finder);
      expect(rect.right, closeTo(800 - 12, 0.01));
      expect(rect.width, closeTo(56, 0.01));
      expect(rect.height, closeTo(56, 0.01));
      expect(rect.top, greaterThanOrEqualTo(12 - 0.01));
      expect(rect.bottom, lessThanOrEqualTo(600 - 12 + 0.01));
      rects.add(rect);
    }
    rects.sort((a, b) => a.top.compareTo(b.top));
    for (var i = 1; i < rects.length; i++) {
      expect(rects[i].top, greaterThanOrEqualTo(rects[i - 1].bottom));
    }
    // No overlay is expanded, so the chat page is displayed and has no icon.
    expect(_icon('chat'), findsNothing);
  });

  testWidgets('tapping a dock icon switches windows and shows the chat icon', (
    tester,
  ) async {
    final manager = await _openManager();
    final session = manager.activeSession!;
    session.fileBrowser.show();
    session.fileBrowser.minimize();
    session.browser.show();
    session.browser.minimize();

    await tester.pumpWidget(_dock(manager));
    await tester.pumpAndSettle();

    final browserStart = tester.getRect(_icon('browser'));
    final filesStart = tester.getRect(_icon('files'));

    await tester.tap(_icon('browser'));
    await tester.pumpAndSettle();
    expect(session.browser.expanded, isTrue);
    expect(_icon('browser'), findsNothing);
    expect(_icon('chat'), findsOneWidget);
    expect(
      find.descendant(
        of: _icon('chat'),
        matching: find.byIcon(Icons.smart_toy),
      ),
      findsOneWidget,
    );
    expect(_icon('files'), findsOneWidget);
    // Showing the chat icon must not move the other icons.
    final chatMid = tester.getRect(_icon('chat'));
    final filesMid = tester.getRect(_icon('files'));
    expect(filesMid.top, closeTo(filesStart.top, 0.01));
    expect(chatMid.top, lessThan(filesMid.top));

    // Tapping the chat icon returns to the chat page by minimizing the browser.
    await tester.tap(_icon('chat'));
    await tester.pumpAndSettle();
    expect(session.browser.expanded, isFalse);
    expect(session.browser.visible, isTrue);
    expect(_icon('chat'), findsNothing);
    expect(_icon('browser'), findsOneWidget);
    expect(tester.getRect(_icon('files')).top, closeTo(filesStart.top, 0.01));
    expect(
      tester.getRect(_icon('browser')).top,
      closeTo(browserStart.top, 0.01),
    );
  });

  testWidgets('dragging an icon snaps back to the right and avoids overlap', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'floatingDock.chat.y': 20.0,
      'floatingDock.browser.y': 200.0,
      'floatingDock.files.y': 200.0,
      'floatingDock.terminal.y': 400.0,
      'floatingDock.todo.y': 480.0,
    });
    final manager = await _openManager();
    final session = manager.activeSession!;
    session.browser.show();
    session.browser.minimize();
    session.fileBrowser.show();
    session.fileBrowser.minimize();

    await tester.pumpWidget(_dock(manager));
    await tester.pumpAndSettle();

    // Both wanted y=200; one is pushed 68px below the other.
    final browserBefore = tester.getRect(_icon('browser'));
    final filesBefore = tester.getRect(_icon('files'));
    expect(browserBefore.right, closeTo(800 - 12, 0.01));
    expect(filesBefore.right, closeTo(800 - 12, 0.01));
    final sorted = [browserBefore, filesBefore]
      ..sort((a, b) => a.top.compareTo(b.top));
    expect(sorted.first.top, closeTo(200, 0.01));
    expect(sorted.last.top, closeTo(268, 0.01));

    await tester.drag(_icon('browser'), const Offset(-220, 140));
    await tester.pumpAndSettle();

    final browserAfter = tester.getRect(_icon('browser'));
    final filesAfter = tester.getRect(_icon('files'));
    expect(browserAfter.right, closeTo(800 - 12, 0.01));
    expect(filesAfter.right, closeTo(800 - 12, 0.01));
    final afterSorted = [browserAfter, filesAfter]
      ..sort((a, b) => a.top.compareTo(b.top));
    expect(
      afterSorted.last.top,
      greaterThanOrEqualTo(afterSorted.first.bottom),
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getDouble('floatingDock.browser.y'), browserAfter.top);
  });

  testWidgets('switching host sessions keeps the same icon position', (
    tester,
  ) async {
    final manager = AppSessionManager(backgroundTasks: false);
    addTearDown(manager.dispose);
    const second = Host(
      id: 'h2',
      name: 'dev2',
      host: '127.0.0.1',
      port: 22,
      username: 'u',
      remotePort: 49374,
      localPort: 49376,
      autoStartServer: false,
    );
    await manager.openHost(_host, '', connect: false, persist: false);
    await manager.openHost(second, '', connect: false, persist: false);
    for (final session in manager.sessions) {
      session.browser.show();
      session.browser.minimize();
    }
    manager.activate('h1');

    await tester.pumpWidget(_dock(manager));
    await tester.pumpAndSettle();
    final before = tester.getRect(_icon('browser'));

    manager.activate('h2');
    await tester.pumpAndSettle();
    final after = tester.getRect(_icon('browser'));

    expect(after.top, closeTo(before.top, 0.01));
    expect(after.left, closeTo(before.left, 0.01));
  });

  testWidgets('long-pressing an icon closes that window', (tester) async {
    final manager = await _openManager();
    final session = manager.activeSession!;
    session.browser.show();
    session.browser.minimize();

    await tester.pumpWidget(_dock(manager));
    await tester.pumpAndSettle();
    expect(_icon('browser'), findsOneWidget);

    await tester.longPress(_icon('browser'));
    await tester.pumpAndSettle();

    expect(session.browser.visible, isFalse);
    expect(_icon('browser'), findsNothing);
  });

  testWidgets('empty dock areas pass taps through to the page below', (
    tester,
  ) async {
    final manager = await _openManager();
    final session = manager.activeSession!;
    session.browser.show();
    session.browser.minimize();
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => taps++,
                  child: const SizedBox.expand(),
                ),
              ),
              Positioned.fill(child: FloatingWindowDock(manager: manager)),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tapAt(const Offset(400, 300));
    expect(taps, 1);
  });

  testWidgets('legacy saved y is reused and x is ignored', (tester) async {
    SharedPreferences.setMockInitialValues({
      'browser.ball.x': 1500.0,
      'browser.ball.y': 222.0,
      'floatingDock.chat.y': 20.0,
      'floatingDock.files.y': 300.0,
      'floatingDock.terminal.y': 380.0,
      'floatingDock.todo.y': 450.0,
    });
    final manager = await _openManager();
    final session = manager.activeSession!;
    session.browser.show();
    session.browser.minimize();

    await tester.pumpWidget(_dock(manager));
    await tester.pumpAndSettle();

    final rect = tester.getRect(_icon('browser'));
    expect(rect.right, closeTo(800 - 12, 0.01));
    expect(rect.top, closeTo(222, 0.01));
  });
}
