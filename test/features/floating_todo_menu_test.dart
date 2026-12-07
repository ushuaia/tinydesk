import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/core/connection_controller.dart';
import 'package:tinydesk/data/host.dart';
import 'package:tinydesk/data/todo_models.dart';
import 'package:tinydesk/data/todo_store.dart';
import 'package:tinydesk/features/todo/floating_todo_host.dart';
import 'package:tinydesk/session/app_session_manager.dart';
import 'package:tinydesk/session/host_session.dart';
import 'package:tinydesk/session/todo_controller.dart';

class _Manager extends AppSessionManager {
  _Manager(this.controller, this.session) : super(backgroundTasks: false) {
    controller.addListener(notifyListeners);
  }

  final TodoController controller;
  final HostSession session;

  @override
  TodoController? get todo => controller;

  @override
  List<HostSession> get sessions => [session];

  @override
  HostSession? get activeSession => session;

  @override
  void showTodo() => controller.show();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the header menu opens above the floating window', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await TodoStore(hostId: 'h1').saveCache(
      TodoSnapshot(
        lists: [
          TodoList(id: 'l1', name: '工作', updatedAt: DateTime.now()),
        ],
      ),
    );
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
    final todo = session.todo..show();
    final manager = _Manager(todo, session);
    addTearDown(manager.dispose);

    await tester.pumpWidget(
      MaterialApp(
        // Mirror app.dart: the floating hosts are siblings above the app
        // navigator, so a menu pushed on the app navigator would be hidden.
        builder: (context, child) => Stack(
          children: [
            child ?? const SizedBox.shrink(),
            Positioned.fill(child: FloatingTodoHost(manager: manager)),
          ],
        ),
        home: const SizedBox.shrink(),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();

    expect(find.text('Rename list'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
  });
}
