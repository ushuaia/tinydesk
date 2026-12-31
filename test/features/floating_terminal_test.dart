import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/platform/window_close.dart';
import 'package:tinydesk/session/app_session_manager.dart';
import 'package:tinydesk/features/terminal/floating_terminal_host.dart';
import 'package:tinydesk/features/workspace/floating_dock.dart';
import 'package:shared_preferences/shared_preferences.dart';

Finder _terminalIcon() => find.byKey(const ValueKey('floating-dock-terminal'));

Widget _terminalWithDock(AppSessionManager manager) => MaterialApp(
  home: Scaffold(
    body: Stack(
      children: [
        FloatingTerminalHost(manager: manager),
        FloatingWindowDock(manager: manager),
      ],
    ),
  ),
);

Future<void> sendWindowEvent(String method) async {
  final data = const StandardMethodCodec().encodeMethodCall(MethodCall(method));
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage('opencode/window', data, (response) {});
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('dock icon expands into the floating window', (tester) async {
    final manager = AppSessionManager(backgroundTasks: false);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      manager.dispose();
    });
    manager.terminal.visible = true;
    manager.terminal.expanded = false;

    await tester.pumpWidget(_terminalWithDock(manager));
    await tester.pumpAndSettle();

    expect(_terminalIcon(), findsOneWidget);

    await tester.tap(_terminalIcon());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byIcon(Icons.close), findsNothing);
    expect(find.byIcon(Icons.remove), findsNothing);
    expect(find.textContaining('Terminal'), findsWidgets);
  });

  testWidgets('minimize returns to the dock icon and close hides it', (
    tester,
  ) async {
    final manager = AppSessionManager(backgroundTasks: false);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      manager.dispose();
    });
    manager.terminal.visible = true;
    manager.terminal.expanded = true;
    WindowCloseHandler.register(
      () async => manager.terminal.close(),
      onMinimizeRequested: () async {
        manager.terminal.minimize();
        return true;
      },
    );
    addTearDown(WindowCloseHandler.unregister);

    await tester.pumpWidget(_terminalWithDock(manager));
    await tester.pump();

    // The yellow light collapses the window to a dock icon.
    await sendWindowEvent('minimizeRequested');
    await tester.pumpAndSettle();
    expect(_terminalIcon(), findsOneWidget);

    // Tapping the dock icon re-opens the window.
    await tester.tap(_terminalIcon());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // The red light closes it (the terminal is the visible overlay).
    await sendWindowEvent('closeRequested');
    await tester.pumpAndSettle();
    expect(manager.terminal.visible, isFalse);
    expect(_terminalIcon(), findsNothing);
  });

  testWidgets('didPopRoute minimizes an expanded terminal', (tester) async {
    final manager = AppSessionManager(backgroundTasks: false);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      manager.dispose();
    });
    manager.terminal.visible = true;
    manager.terminal.expanded = true;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: FloatingTerminalHost(manager: manager)),
      ),
    );
    await tester.pump();

    final handled = await tester.binding.handlePopRoute();

    expect(handled, isTrue);
    expect(manager.terminal.expanded, isFalse);
    expect(manager.terminal.visible, isTrue);
  });

  testWidgets('didPopRoute is not handled when minimized to the ball', (
    tester,
  ) async {
    final manager = AppSessionManager(backgroundTasks: false);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      manager.dispose();
    });
    manager.terminal.visible = true;
    manager.terminal.expanded = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: FloatingTerminalHost(manager: manager)),
      ),
    );
    await tester.pump();

    final handled = await tester.binding.handlePopRoute();

    expect(handled, isFalse);
  });
}
