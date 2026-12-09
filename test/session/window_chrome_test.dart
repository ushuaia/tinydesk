import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/session/browser_controller.dart';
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
    expect(frontWindowOf(t, null, null, null), FrontWindow.terminal);
  });

  test('a terminal ball is not a front window', () {
    final t = terminal()
      ..visible = true
      ..expanded = false;
    addTearDown(t.dispose);
    expect(frontWindowOf(t, null, null, null), FrontWindow.none);
  });

  test('a terminal ball does not hide an expanded file browser', () {
    final t = terminal()
      ..visible = true
      ..expanded = false;
    final b = FileBrowserController()..show();
    addTearDown(t.dispose);
    addTearDown(b.dispose);
    expect(frontWindowOf(t, b, null, null), FrontWindow.fileBrowser);
  });

  test('the terminal wins when every window is expanded', () {
    final t = terminal()
      ..visible = true
      ..expanded = true;
    final b = FileBrowserController()..show();
    final d = TodoController()..show();
    final w = BrowserController()..show();
    addTearDown(t.dispose);
    addTearDown(b.dispose);
    addTearDown(d.dispose);
    addTearDown(w.dispose);
    expect(frontWindowOf(t, b, d, w), FrontWindow.terminal);
  });

  test('the browser window sits above todos and the file browser', () {
    final b = FileBrowserController()..show();
    final d = TodoController()..show();
    final w = BrowserController()..show();
    addTearDown(b.dispose);
    addTearDown(d.dispose);
    addTearDown(w.dispose);
    expect(frontWindowOf(null, b, d, w), FrontWindow.browser);
  });

  test('a browser ball is not a front window', () {
    final w = BrowserController()
      ..show()
      ..minimize();
    addTearDown(w.dispose);
    expect(frontWindowOf(null, null, null, w), FrontWindow.none);
  });

  group('Cmd+~ cycle', () {
    test('nothing open does nothing', () {
      expect(
        nextOverlayStep(
          terminalOpen: false,
          browserOpen: false,
          todoOpen: false,
          webOpen: false,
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
          webOpen: false,
          current: FrontWindow.none,
        ),
        FrontWindow.terminal,
      );
      expect(
        nextOverlayStep(
          terminalOpen: true,
          browserOpen: false,
          todoOpen: false,
          webOpen: false,
          current: FrontWindow.terminal,
        ),
        FrontWindow.none,
      );
    });

    test('only the browser window open cycles it to main page and back', () {
      expect(
        nextOverlayStep(
          terminalOpen: false,
          browserOpen: false,
          todoOpen: false,
          webOpen: true,
          current: FrontWindow.none,
        ),
        FrontWindow.browser,
      );
      expect(
        nextOverlayStep(
          terminalOpen: false,
          browserOpen: false,
          todoOpen: false,
          webOpen: true,
          current: FrontWindow.browser,
        ),
        FrontWindow.none,
      );
    });

    test('all open cycle main page, terminal, files, todos, browser', () {
      const open = (
        terminalOpen: true,
        browserOpen: true,
        todoOpen: true,
        webOpen: true,
      );
      FrontWindow? step(FrontWindow current) => nextOverlayStep(
        terminalOpen: open.terminalOpen,
        browserOpen: open.browserOpen,
        todoOpen: open.todoOpen,
        webOpen: open.webOpen,
        current: current,
      );
      expect(step(FrontWindow.none), FrontWindow.terminal);
      expect(step(FrontWindow.terminal), FrontWindow.fileBrowser);
      expect(step(FrontWindow.fileBrowser), FrontWindow.todo);
      expect(step(FrontWindow.todo), FrontWindow.browser);
      expect(step(FrontWindow.browser), FrontWindow.none);
    });
  });

  test('no session and no windows means native behaviour', () {
    expect(frontWindowOf(null, null, null, null), FrontWindow.none);
  });
}
