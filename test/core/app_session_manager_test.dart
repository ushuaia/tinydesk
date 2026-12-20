import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/data/shell_session.dart';
import 'package:tinydesk/session/app_session_manager.dart';
import 'package:tinydesk/session/terminal_controller.dart';
import 'package:tinydesk/session/window_chrome.dart';
import 'package:tinydesk/core/connection_controller.dart';
import 'package:tinydesk/core/connection_state.dart';
import 'package:tinydesk/data/host.dart';
import 'package:tinydesk/data/host_repository.dart';
import 'package:tinydesk/data/host_store.dart';
import 'package:tinydesk/data/open_sessions_store.dart';
import 'package:tinydesk/data/private_key_store.dart';
import 'package:tinydesk/data/remote_file.dart';
import 'package:tinydesk/opencode/opencode_client.dart';
import 'package:tinydesk/ssh/tunnel_session.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSession implements TunnelSession {
  bool isClosed = false;
  final Completer<void> _closed = Completer<void>();

  @override
  Future<void> get closed => _closed.future;

  @override
  Future<ServerStatus> probe(String baseUrl) async => ServerStatus.online;

  @override
  Future<String> createPairLink(String localBaseUrl) async =>
      'http://127.0.0.1:49374/auth/connect/test';

  @override
  Future<void> startService() async {}

  @override
  Future<List<RemoteFile>> listDirectory(String path) async => [];

  @override
  Future<String> readText(String path) async => '';

  @override
  Future<Uint8List> readBytes(String path) async => Uint8List(0);

  @override
  Future<Uint8List> readHead(String path, int length) async => Uint8List(0);

  @override
  Future<String> runCommand(String command) async => '';

  @override
  Future<void> delete(String path) async {}

  @override
  Future<void> writeText(String path, String content) async {}

  @override
  Future<void> createDirectory(String path) async {}

  @override
  Future<void> downloadFile(String remotePath, File destination) async {}

  @override
  Future<DateTime?> statModified(String path) async => null;

  @override
  Future<String> homeDirectory() async => '/home/test';

  @override
  Future<ShellSession> openShell({int width = 80, int height = 24}) {
    throw UnimplementedError();
  }

  @override
  Future<void> keepAlive() async {}

  @override
  Future<void> close() async {
    isClosed = true;
  }
}

Host _host(String id) => Host(
  id: id,
  name: id,
  host: '10.0.0.2',
  port: 22,
  username: 'me',
  remotePort: 49374,
  localPort: 49375,
  autoStartServer: false,
);

ConnectionController _controller(List<_FakeSession> sessions) {
  return ConnectionController(
    opener: (host, key, passphrase, onUnknown, onChanged) async {
      final session = _FakeSession();
      sessions.add(session);
      return session;
    },
  );
}

AppSessionManager _manager(List<_FakeSession> sessions) {
  return AppSessionManager(
    connectionFactory: () => _controller(sessions),
    backgroundTasks: false,
  );
}

/// A terminal session whose shells can be opened and closed by the test.
class _FakeShell implements ShellSession {
  final StreamController<Uint8List> _out = StreamController<Uint8List>();
  final StreamController<Uint8List> _in = StreamController<Uint8List>();
  final Completer<void> _done = Completer<void>();

  @override
  Stream<Uint8List> get stdout => _out.stream;

  @override
  StreamSink<Uint8List> get stdin => _in.sink;

  @override
  void resizeTerminal(
    int width,
    int height, [
    int pixelWidth = 0,
    int pixelHeight = 0,
  ]) {}

  @override
  Future<void> get done => _done.future;

  @override
  void close() {
    if (!_done.isCompleted) _done.complete();
    unawaited(_out.close());
    unawaited(_in.close());
  }
}

class _ShellSession extends _FakeSession {
  final List<_FakeShell> shells = [];

  @override
  Future<ShellSession> openShell({int width = 80, int height = 24}) async {
    final shell = _FakeShell();
    shells.add(shell);
    return shell;
  }
}

/// Records lifecycle-driven reconnect requests instead of dialing.
class _RecordingController extends ConnectionController {
  _RecordingController(List<_FakeSession> sessions)
    : super(
        retryCooldown: Duration.zero,
        opener: (host, key, passphrase, onUnknown, onChanged) async {
          final session = _FakeSession();
          sessions.add(session);
          return session;
        },
      );

  int resumes = 0;

  @override
  void resumeIfDropped() {
    resumes++;
  }
}

class _RestoreStore extends OpenSessionsStore {
  _RestoreStore(this.snapshot);

  final OpenSessionsSnapshot snapshot;
  int saves = 0;

  @override
  Future<OpenSessionsSnapshot> load() async => snapshot;

  @override
  Future<void> save(OpenSessionsSnapshot snapshot) async {
    saves++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('connect activates host and reaches ready', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');

    expect(manager.activeHost?.id, 'h1');
    expect(manager.isReady, isTrue);
    expect(manager.connection.state.phase, ConnectionPhase.ready);
  });

  test('disconnect closes only the active session', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    await manager.disconnect();

    expect(manager.activeHost, isNull);
    expect(manager.sessions, isEmpty);
    expect(manager.connection.state.phase, ConnectionPhase.idle);
    expect(sessions.single.isClosed, isTrue);
  });

  test('cycleHost wraps around the open sessions', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    await manager.connect(_host('h2'), 'KEY');
    manager.activate('h1');

    manager.cycleHost();
    expect(manager.activeHost?.id, 'h2');
    manager.cycleHost();
    expect(manager.activeHost?.id, 'h1');
  });

  test('cycleHost does nothing with a single session', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    manager.cycleHost();
    expect(manager.activeHost?.id, 'h1');
  });

  test('opening another host keeps the previous session alive', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    await manager.connect(_host('h2'), 'KEY');

    expect(manager.activeHost?.id, 'h2');
    expect(manager.sessions, hasLength(2));
    expect(sessions, hasLength(2));
    // Multi-session: the first host's tunnel and terminal stay alive.
    expect(sessions.first.isClosed, isFalse);
    expect(sessions.last.isClosed, isFalse);

    // Switching back only changes the active session.
    manager.activate('h1');
    expect(manager.activeHost?.id, 'h1');
    expect(sessions.first.isClosed, isFalse);
  });

  test('closeSession tears down only that host', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    await manager.connect(_host('h2'), 'KEY');
    await manager.closeSession('h1');

    expect(manager.sessions, hasLength(1));
    expect(manager.activeHost?.id, 'h2');
    expect(sessions.first.isClosed, isTrue);
    expect(sessions.last.isClosed, isFalse);
  });

  test('restoring several sessions persists the set once', () async {
    final repository = HostRepository(SharedPreferencesHostStore());
    final keyStore = PrivateKeyStore();
    await repository.upsert(_host('h1'));
    await repository.upsert(_host('h2'));
    await keyStore.save('h1', 'KEY1', null);
    await keyStore.save('h2', 'KEY2', null);

    final store = _RestoreStore(
      const OpenSessionsSnapshot(hostIds: ['h1', 'h2'], activeHostId: 'h2'),
    );
    final sessions = <_FakeSession>[];
    final manager = AppSessionManager(
      connectionFactory: () => _controller(sessions),
      backgroundTasks: false,
      openSessionsStore: store,
    );
    addTearDown(manager.dispose);

    await manager.restore(repository: repository, keyStore: keyStore);

    expect(manager.sessions, hasLength(2));
    expect(manager.activeHost?.id, 'h2');
    expect(store.saves, 1);
  });

  test('closing the active session activates its neighbour', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    await manager.connect(_host('h2'), 'KEY');
    await manager.connect(_host('h3'), 'KEY');

    manager.activate('h1');
    await manager.closeSession('h1');
    expect(manager.activeHost?.id, 'h2');

    await manager.closeSession('h2');
    expect(manager.activeHost?.id, 'h3');
  });

  test('open sessions persist and restore on next launch', () async {
    final sessions = <_FakeSession>[];
    final repository = HostRepository(SharedPreferencesHostStore());
    final keyStore = PrivateKeyStore();
    await repository.upsert(_host('h1'));
    await repository.upsert(_host('h2'));
    await keyStore.save('h1', 'KEY1', null);
    await keyStore.save('h2', 'KEY2', null);

    final first = _manager(sessions);
    await first.connect(_host('h1'), 'KEY1');
    await first.connect(_host('h2'), 'KEY2');
    first.activate('h1');
    await Future<void>.delayed(Duration.zero);
    // Persist is async; give it a tick.
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final stored = await OpenSessionsStore().load();
    expect(stored.hostIds, ['h1', 'h2']);
    expect(stored.activeHostId, 'h1');
    first.dispose();

    final restoredSessions = <_FakeSession>[];
    final second = _manager(restoredSessions);
    addTearDown(second.dispose);
    await second.restore(repository: repository, keyStore: keyStore);

    expect(second.sessions, hasLength(2));
    expect(second.activeHost?.id, 'h1');
  });

  test('each session owns a file browser controller', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');

    final session = manager.activeSession!;
    expect(manager.fileBrowser, same(session.fileBrowser));
    expect(manager.fileBrowserOf('h1'), same(session.fileBrowser));
    expect(manager.fileBrowser!.visible, isFalse);
  });

  test('closing a session drops its file browser', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    await manager.closeSession('h1');

    expect(manager.fileBrowser, isNull);
    expect(manager.fileBrowserOf('h1'), isNull);
  });

  test('sessionOf returns a session by host id', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');

    expect(manager.sessionOf('h1'), same(manager.activeSession));
    expect(manager.sessionOf('missing'), isNull);
  });

  test('showing the file browser collapses the terminal window', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    final session = manager.activeSession!;
    await session.terminal.show();
    expect(session.terminal.expanded, isTrue);

    manager.showFileBrowser();

    expect(session.terminal.expanded, isFalse);
    expect(session.fileBrowser.expanded, isTrue);
    expect(session.fileBrowser.visible, isTrue);
  });

  test('showing the terminal collapses the file browser', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    final session = manager.activeSession!;
    session.fileBrowser.show();

    await manager.showTerminal();

    expect(session.fileBrowser.expanded, isFalse);
    expect(session.fileBrowser.visible, isTrue);
    expect(session.terminal.expanded, isTrue);
  });

  test('handleFileBrowserBack minimizes only an expanded browser', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    final session = manager.activeSession!;

    expect(manager.handleFileBrowserBack(), isFalse);

    manager.showFileBrowser();
    expect(session.fileBrowser.expanded, isTrue);

    expect(manager.handleFileBrowserBack(), isTrue);
    expect(session.fileBrowser.expanded, isFalse);
    expect(session.fileBrowser.visible, isTrue);
  });

  test('showing the todo window collapses the other overlays', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    final session = manager.activeSession!;
    await session.terminal.show();
    manager.showFileBrowser();

    manager.showTodo();

    expect(session.todo.expanded, isTrue);
    expect(session.todo.visible, isTrue);
    expect(session.terminal.expanded, isFalse);
    expect(session.fileBrowser.expanded, isFalse);
  });

  test('showing files or terminal collapses the todo window', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    final session = manager.activeSession!;

    manager.showTodo();
    manager.showFileBrowser();
    expect(session.todo.expanded, isFalse);
    expect(session.todo.visible, isTrue);

    manager.showTodo();
    await manager.showTerminal();
    expect(session.todo.expanded, isFalse);
    expect(session.terminal.expanded, isTrue);
  });

  test('changing the todo window state notifies the manager', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    manager.showTodo();

    var notifications = 0;
    manager.addListener(() => notifications++);

    manager.todo!.close();

    expect(notifications, greaterThan(0));
    expect(manager.todo!.visible, isFalse);
  });

  test('handleTodoBack minimizes only an expanded todo window', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    final session = manager.activeSession!;

    expect(manager.handleTodoBack(), isFalse);

    manager.showTodo();
    expect(manager.handleTodoBack(), isTrue);
    expect(session.todo.expanded, isFalse);
    expect(session.todo.visible, isTrue);
  });

  test(
    'resume reconnects a host that was healthy before backgrounding',
    () async {
      final sessions = <_FakeSession>[];
      final controller = _RecordingController(sessions);
      final manager = AppSessionManager(
        connectionFactory: () => controller,
        backgroundTasks: false,
      );
      addTearDown(manager.dispose);

      await manager.connect(_host('h1'), 'KEY');
      expect(controller.state.phase, ConnectionPhase.ready);

      manager.didChangeAppLifecycleState(AppLifecycleState.paused);
      controller.state = const ConnectionSnapshot(
        phase: ConnectionPhase.failed,
        message: 'lost',
      );
      manager.didChangeAppLifecycleState(AppLifecycleState.resumed);

      expect(controller.resumes, 1);
    },
  );

  test('resume ignores a host that was already failed', () async {
    final sessions = <_FakeSession>[];
    final controller = _RecordingController(sessions);
    final manager = AppSessionManager(
      connectionFactory: () => controller,
      backgroundTasks: false,
    );
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    controller.state = const ConnectionSnapshot(
      phase: ConnectionPhase.failed,
      message: 'lost',
    );

    manager.didChangeAppLifecycleState(AppLifecycleState.paused);
    manager.didChangeAppLifecycleState(AppLifecycleState.resumed);

    expect(controller.resumes, 0);
  });

  test('resume leaves a still-healthy host alone on a focus change', () async {
    final sessions = <_FakeSession>[];
    final controller = _RecordingController(sessions);
    final manager = AppSessionManager(
      connectionFactory: () => controller,
      backgroundTasks: false,
    );
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    manager.didChangeAppLifecycleState(AppLifecycleState.inactive);
    manager.didChangeAppLifecycleState(AppLifecycleState.resumed);

    expect(controller.resumes, 0);
  });

  test('a later terminal tab notifies the manager when it changes', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    final session = manager.activeSession!;
    final second = session.addTerminal();

    var notified = 0;
    manager.addListener(() => notified++);

    second.toggleCtrl();
    expect(notified, 1);

    session.selectTerminal(0);
    session.terminals[0].toggleAlt();
    expect(notified, 2);
  });

  test('closing a terminal tab disposes it and keeps the others', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    final session = manager.activeSession!;
    final first = session.terminals.first;
    final second = session.addTerminal();

    await session.closeTerminalAt(1);

    expect(session.terminals, [first]);
    expect(() => second.addListener(() {}), throwsA(isA<FlutterError>()));
    expect(session.addTerminal(), isNotNull);
  });

  test('closing a session disposes every terminal tab', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    final session = manager.activeSession!;
    final first = session.terminals.first;
    final second = session.addTerminal();

    await manager.closeSession('h1');

    expect(session.terminals, isEmpty);
    expect(() => first.addListener(() {}), throwsA(isA<FlutterError>()));
    expect(() => second.addListener(() {}), throwsA(isA<FlutterError>()));
  });

  test('a reconnect reopens every terminal tab shell', () async {
    final opened = <_ShellSession>[];
    final manager = AppSessionManager(
      connectionFactory: () => ConnectionController(
        retryCooldown: Duration.zero,
        opener: (host, key, pass, onUnknown, onChanged) async {
          final session = _ShellSession();
          opened.add(session);
          return session;
        },
      ),
      backgroundTasks: false,
    );
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    final host = manager.activeSession!;

    await host.terminal.show();
    final second = host.addTerminal();
    await second.show();
    expect(opened.single.shells, hasLength(2));
    expect(
      host.terminals.map((terminal) => terminal.status),
      everyElement(TerminalStatus.open),
    );

    // The link dies: both shells close (their PTYs vanish).
    for (final shell in opened.single.shells) {
      shell.close();
    }
    await pumpEventQueue();
    expect(
      host.terminals.map((terminal) => terminal.status),
      everyElement(TerminalStatus.closed),
    );

    // A reconnect reopens the shell of every tab, not only the active one.
    await manager.retry('h1');
    await pumpEventQueue();

    expect(opened, hasLength(2));
    expect(opened.last.shells, hasLength(2));
    expect(
      host.terminals.map((terminal) => terminal.status),
      everyElement(TerminalStatus.open),
    );
  });

  test('Cmd+~ cycle includes the browser window', () async {
    final sessions = <_FakeSession>[];
    final manager = _manager(sessions);
    addTearDown(manager.dispose);

    await manager.connect(_host('h1'), 'KEY');
    final session = manager.activeSession!;

    // Only the browser is open: cycling from main opens it, cycling again
    // minimizes it back to the ball.
    manager.showBrowser();
    var stop = await manager.cycleOverlay();
    expect(stop, FrontWindow.none);
    expect(session.browser.expanded, isFalse);
    expect(session.browser.visible, isTrue);

    stop = await manager.cycleOverlay();
    expect(stop, FrontWindow.browser);
    expect(session.browser.expanded, isTrue);

    // Terminal and browser both open: browser -> main page -> terminal.
    await manager.showTerminal();
    manager.showBrowser();
    stop = await manager.cycleOverlay();
    expect(stop, FrontWindow.none);
    expect(session.browser.expanded, isFalse);
    expect(session.terminal.expanded, isFalse);

    stop = await manager.cycleOverlay();
    expect(stop, FrontWindow.terminal);
    expect(session.terminal.expanded, isTrue);
    expect(session.browser.expanded, isFalse);
  });
}
