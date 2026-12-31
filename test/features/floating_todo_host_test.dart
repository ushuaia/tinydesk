import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/features/todo/floating_todo_host.dart';
import 'package:tinydesk/features/workspace/floating_dock.dart';
import 'package:tinydesk/session/app_session_manager.dart';
import 'package:tinydesk/session/host_session.dart';
import 'package:tinydesk/session/todo_controller.dart';

class _FakeManager extends AppSessionManager {
  _FakeManager(this.controller) : super(backgroundTasks: false) {
    controller.addListener(notifyListeners);
  }

  final TodoController controller;
  int shows = 0;

  @override
  TodoController? get todo => controller;

  @override
  List<HostSession> get sessions => const [];

  @override
  HostSession? get activeSession => null;

  @override
  void showTodo() {
    shows++;
    controller.show();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Widget host(_FakeManager manager) => MaterialApp(
    home: Scaffold(
      body: Stack(
        children: [
          FloatingTodoHost(manager: manager),
          FloatingWindowDock(manager: manager),
        ],
      ),
    ),
  );

  Finder icon() => find.byKey(const ValueKey('floating-dock-todo'));

  testWidgets('stays invisible until the controller shows it', (tester) async {
    final controller = TodoController();
    final manager = _FakeManager(controller);
    addTearDown(manager.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(host(manager));
    expect(icon(), findsNothing);
  });

  testWidgets(
    'minimized shows a dock icon and tapping it restores the window',
    (tester) async {
      final controller = TodoController()
        ..show()
        ..minimize();
      final manager = _FakeManager(controller);
      addTearDown(manager.dispose);
      addTearDown(controller.dispose);

      await tester.pumpWidget(host(manager));
      await tester.pumpAndSettle();
      expect(icon(), findsOneWidget);

      await tester.tap(icon());
      await tester.pump();

      expect(manager.shows, 1);
      expect(controller.expanded, isTrue);
    },
  );

  testWidgets('long-pressing the icon closes the window', (tester) async {
    final controller = TodoController()
      ..show()
      ..minimize();
    final manager = _FakeManager(controller);
    addTearDown(manager.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(host(manager));
    await tester.pumpAndSettle();
    await tester.longPress(icon());
    await tester.pump();

    expect(controller.visible, isFalse);
  });
}
