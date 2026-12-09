import 'browser_controller.dart';
import 'file_browser_controller.dart';
import 'terminal_controller.dart';
import 'todo_controller.dart';

/// The overlay window that is actually on screen.
///
/// A minimized overlay (the floating ball) is still `visible`, so it must not
/// count here: the traffic-light actions always target the window the user can
/// see, never a ball.
enum FrontWindow { none, terminal, fileBrowser, todo, browser }

/// Picks the visible window. The terminal is drawn above everything, the todo
/// window above the file browser (see the stack in `app.dart`).
FrontWindow frontWindowOf(
  TerminalController? terminal,
  FileBrowserController? fileBrowser,
  TodoController? todo,
  BrowserController? browser,
) {
  if (terminal != null && terminal.visible && terminal.expanded) {
    return FrontWindow.terminal;
  }
  if (browser != null && browser.visible && browser.expanded) {
    return FrontWindow.browser;
  }
  if (todo != null && todo.visible && todo.expanded) {
    return FrontWindow.todo;
  }
  if (fileBrowser != null && fileBrowser.visible && fileBrowser.expanded) {
    return FrontWindow.fileBrowser;
  }
  return FrontWindow.none;
}

/// Next stop when cycling overlays with Cmd+~.
///
/// Only overlays that are still open (expanded or collapsed to a ball) take
/// part, so the cycle has exactly as many stops as the user has open:
/// [main page] + terminal? + file browser? + todo?. Returns `null` when
/// nothing is open, in which case the shortcut does nothing.
FrontWindow? nextOverlayStep({
  required bool terminalOpen,
  required bool browserOpen,
  required bool todoOpen,
  required bool webOpen,
  required FrontWindow current,
}) {
  final stops = <FrontWindow>[
    FrontWindow.none,
    if (terminalOpen) FrontWindow.terminal,
    if (browserOpen) FrontWindow.fileBrowser,
    if (todoOpen) FrontWindow.todo,
    if (webOpen) FrontWindow.browser,
  ];
  if (stops.length == 1) return null;
  final index = stops.indexOf(current);
  return stops[(index + 1) % stops.length];
}
