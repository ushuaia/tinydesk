import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/host.dart';
import '../session/file_browser_controller.dart';
import '../session/terminal_controller.dart';
import '../core/connection_controller.dart';
import 'browser_controller.dart';
import 'todo_controller.dart';
import '../core/connection_state.dart';
import '../core/app_language.dart';

/// One host's live session: its tunnel/connection and its own terminal.
///
/// Sessions live side by side in [AppSessionManager]. Switching the active
/// host only changes what is displayed — every session's SSH tunnel, web
/// view state and terminal shell stay alive until the session is closed
/// explicitly.
class HostSession {
  HostSession({
    required this.host,
    required this.connection,
    required this.privateKey,
    this.passphrase,
  }) {
    fileBrowser = FileBrowserController();
    terminals.add(_createTerminal());
  }

  Host host;
  String privateKey;
  String? passphrase;
  final ConnectionController connection;
  final TodoController todo = TodoController();
  final BrowserController browser = BrowserController();
  final List<TerminalController> terminals = [];
  int activeTerminalIndex = 0;
  late final FileBrowserController fileBrowser;

  /// Called whenever any of the shell tabs changes (status, window state,
  /// font size...). Attached to every tab by [HostSession], including tabs
  /// added later, so the floating window always repaints the active tab.
  VoidCallback? onTerminalsChanged;

  void _onTerminalChanged() => onTerminalsChanged?.call();

  TerminalController _createTerminal() {
    final controller = TerminalController(
      sessionProvider: () => connection.session,
    );
    controller.addListener(_onTerminalChanged);
    return controller;
  }

  /// The shell tab currently shown for this host.
  ///
  /// Throws when no tab exists (after [disposeTerminals] or if a caller
  /// closed the last tab): silently creating a controller here would leak
  /// one nobody disposes.
  TerminalController get terminal {
    if (terminals.isEmpty) {
      throw StateError('HostSession has no terminal tabs');
    }
    if (activeTerminalIndex >= terminals.length) {
      activeTerminalIndex = terminals.length - 1;
    }
    return terminals[activeTerminalIndex];
  }

  /// Adds a shell tab and makes it active. The new tab inherits the window
  /// state so switching feels seamless.
  TerminalController addTerminal() {
    final current = terminals.isEmpty ? null : terminal;
    final next = _createTerminal()
      ..visible = current?.visible ?? true
      ..expanded = current?.expanded ?? true;
    terminals.add(next);
    activeTerminalIndex = terminals.length - 1;
    return next;
  }

  /// Closes one shell tab and disposes it. When the last one closes the
  /// floating terminal disappears with it.
  Future<void> closeTerminalAt(int index) async {
    if (index < 0 || index >= terminals.length) return;
    final removed = terminals.removeAt(index);
    removed.removeListener(_onTerminalChanged);
    await removed.close();
    removed.dispose();
    if (activeTerminalIndex >= terminals.length) {
      activeTerminalIndex = terminals.length - 1;
    }
    if (activeTerminalIndex < 0) activeTerminalIndex = 0;
  }

  /// Disposes every shell tab controller. Call after [close] closed the
  /// shells (session teardown) so background tabs are not leaked.
  void disposeTerminals() {
    for (final controller in terminals) {
      controller.removeListener(_onTerminalChanged);
      controller.dispose();
    }
    terminals.clear();
    activeTerminalIndex = 0;
  }

  /// Display title of a shell tab: the custom name when renamed, otherwise
  /// the default numbered title.
  String terminalTitle(int index) {
    if (index < 0 || index >= terminals.length) return '';
    final custom = terminals[index].customTitle;
    if (custom != null && custom.isNotEmpty) return custom;
    return AppL10n.t.terminalTabName(index + 1);
  }

  Future<void> renameTerminal(int index, String title) async {
    if (index < 0 || index >= terminals.length) return;
    terminals[index].customTitle = title.trim().isEmpty ? null : title.trim();
  }

  void selectTerminal(int index) {
    if (index < 0 || index >= terminals.length) return;
    if (index == activeTerminalIndex) return;
    final previous = terminal;
    terminals[index]
      ..visible = previous.visible
      ..expanded = previous.expanded;
    activeTerminalIndex = index;
    terminals[index].focusNode.requestFocus();
  }

  ConnectionSnapshot get snapshot => connection.state;

  ConnectionPhase get phase => connection.state.phase;

  bool get isReady => connection.state.phase == ConnectionPhase.ready;

  /// Explicitly closes this session: terminates the shell and disconnects.
  Future<void> close() async {
    for (final controller in terminals.toList()) {
      await controller.close();
    }
    await connection.disconnect();
  }
}
