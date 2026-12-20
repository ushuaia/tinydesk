import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/features/todo/floating_todo_host.dart';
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
    home: Stack(children: [FloatingTodoHost(manager: manager)]),
  );

  testWidgets('stays invisible until the controller shows it', (tester) async {
    final controller = TodoController();
    final manager = _FakeManager(controller);
    addTearDown(manager.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(host(manager));
    expect(find.byIcon(Icons.checklist), findsNothing);
  });

  testWidgets('minimized shows a ball and tapping it restores the window', (
    tester,
  ) async {
    final controller = TodoController()
      ..show()
      ..minimize();
    final manager = _FakeManager(controller);
    addTearDown(manager.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(host(manager));
    expect(find.byIcon(Icons.checklist), findsOneWidget);

    await tester.tap(find.byIcon(Icons.checklist));
    await tester.pump();

    expect(manager.shows, 1);
    expect(controller.expanded, isTrue);
  });

  testWidgets('long-pressing the ball closes the window', (tester) async {
    final controller = TodoController()
      ..show()
      ..minimize();
    final manager = _FakeManager(controller);
    addTearDown(manager.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(host(manager));
    await tester.longPress(find.byIcon(Icons.checklist));
    await tester.pump();

    expect(controller.visible, isFalse);
  });

  testWidgets('an unsaved ball rests at the default corner', (tester) async {
    final controller = TodoController()
      ..show()
      ..minimize();
    final manager = _FakeManager(controller);
    addTearDown(manager.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(host(manager));
    await tester.pump();

    final center = tester.getCenter(find.byIcon(Icons.checklist));
    expect(center.dx, closeTo(800 - 12 - 28, 0.01));
    expect(center.dy, closeTo(600 * 0.72 + 28, 0.01));
  });
}
