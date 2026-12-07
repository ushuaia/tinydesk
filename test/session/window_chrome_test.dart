import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/session/file_browser_controller.dart';
import 'package:tinydesk/session/terminal_controller.dart';
import 'package:tinydesk/session/todo_controller.dart';
import 'package:tinydesk/session/window_chrome.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  TerminalController terminal() =>
      TerminalController(sessionProvider: () => null);

  test('an expanded terminal is the front window', () {
    final t = terminal()
      ..visible = true
      ..expanded = true;
    addTearDown(t.dispose);
    expect(frontWindowOf(t, null, null), FrontWindow.terminal);
  });

  test('a terminal ball is not a front window', () {
    final t = terminal()
      ..visible = true
      ..expanded = false;
    addTearDown(t.dispose);
    expect(frontWindowOf(t, null, null), FrontWindow.none);
  });

  test('a terminal ball does not hide an expanded file browser', () {
    final t = terminal()
      ..visible = true
      ..expanded = false;
    final b = FileBrowserController()..show();
    addTearDown(t.dispose);
    addTearDown(b.dispose);
    expect(frontWindowOf(t, b, null), FrontWindow.fileBrowser);
  });

  test('the terminal wins when every window is expanded', () {
    final t = terminal()
      ..visible = true
      ..expanded = true;
    final b = FileBrowserController()..show();
    final d = TodoController()..show();
    addTearDown(t.dispose);
    addTearDown(b.dispose);
    addTearDown(d.dispose);
    expect(frontWindowOf(t, b, d), FrontWindow.terminal);
  });

  test('the todo window sits above the file browser', () {
    final b = FileBrowserController()..show();
    final d = TodoController()..show();
    addTearDown(b.dispose);
    addTearDown(d.dispose);
    expect(frontWindowOf(null, b, d), FrontWindow.todo);
  });

  test('a todo ball is not a front window', () {
    final d = TodoController()
      ..show()
      ..minimize();
    addTearDown(d.dispose);
    expect(frontWindowOf(null, null, d), FrontWindow.none);
  });

  group('Cmd+~ cycle', () {
    test('nothing open does nothing', () {
      expect(
        nextOverlayStep(
          terminalOpen: false,
          browserOpen: false,
          todoOpen: false,
          current: FrontWindow.none,
        ),
        isNull,
      );
    });

    test('only the terminal open cycles terminal to main page to terminal', () {
      expect(
        nextOverlayStep(
          terminalOpen: true,
          browserOpen: false,
          todoOpen: false,
          current: FrontWindow.none,
        ),
        FrontWindow.terminal,
      );
      expect(
        nextOverlayStep(
          terminalOpen: true,
          browserOpen: false,
          todoOpen: false,
          current: FrontWindow.terminal,
        ),
        FrontWindow.none,
      );
    });

    test('only the todo open cycles todo to main page to todo', () {
      expect(
        nextOverlayStep(
          terminalOpen: false,
          browserOpen: false,
          todoOpen: true,
          current: FrontWindow.none,
        ),
        FrontWindow.todo,
      );
      expect(
        nextOverlayStep(
          terminalOpen: false,
          browserOpen: false,
          todoOpen: true,
          current: FrontWindow.todo,
        ),
        FrontWindow.none,
      );
    });

    test('all open cycle main page, terminal, browser, todo', () {
      const open = (terminalOpen: true, browserOpen: true, todoOpen: true);
      FrontWindow? step(FrontWindow current) => nextOverlayStep(
        terminalOpen: open.terminalOpen,
        browserOpen: open.browserOpen,
        todoOpen: open.todoOpen,
        current: current,
      );
      expect(step(FrontWindow.none), FrontWindow.terminal);
      expect(step(FrontWindow.terminal), FrontWindow.fileBrowser);
      expect(step(FrontWindow.fileBrowser), FrontWindow.todo);
      expect(step(FrontWindow.todo), FrontWindow.none);
    });
  });

  test('no session and no windows means native behaviour', () {
    expect(frontWindowOf(null, null, null), FrontWindow.none);
  });
}
