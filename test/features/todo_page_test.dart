import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/data/browser_session.dart';
import 'package:tinydesk/data/site_store.dart';
import 'package:tinydesk/features/browser/site_browser_page.dart';
import 'package:tinydesk/data/todo_models.dart';
import 'package:tinydesk/data/todo_store.dart';
import 'package:tinydesk/features/todo/todo_page.dart';
import 'package:tinydesk/features/workspace/floating_window_header.dart';

import '../support/fake_remote_fs.dart';

const _root = '/home/test/.tinydesk/todolist';

TodoItem _item(
  String id, {
  String listId = 'l1',
  String title = 'task',
  bool done = false,
  String updatedAt = '2026-12-01T10:00:00Z',
}) {
  return TodoItem(
    id: id,
    listId: listId,
    title: title,
    done: done,
    createdAt: DateTime.parse('2026-12-01T00:00:00Z'),
    updatedAt: DateTime.parse(updatedAt),
  );
}

TodoList _list(String id, {String name = 'list'}) => TodoList(
  id: id,
  name: name,
  updatedAt: DateTime.parse('2026-12-01T10:00:00Z'),
);

Future<TodoSnapshot> _seedCache(TodoSnapshot snapshot) async {
  await TodoStore(hostId: 'h1').saveCache(snapshot);
  return snapshot;
}

Widget _page(FakeRemoteFs? fs, {bool localOnly = false}) => MaterialApp(
  home: TodoPage(
    hostName: 'dev',
    store: TodoStore(hostId: 'h1'),
    tunnel: () => fs,
    localOnly: localOnly,
  ),
);

Future<void> _dispose(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump();
}

Widget _browserPage(FakeRemoteFs? fs, {bool isLocal = false}) => MaterialApp(
  home: Scaffold(
    body: SiteBrowserPage(
      hostName: 'dev',
      store: SiteStore(hostId: 'h1'),
      tunnel: () => fs,
      isLocal: isLocal,
    ),
  ),
);

Future<void> _tapAddItem(WidgetTester tester, String listId) async {
  final row = find.byKey(ValueKey('todo-list-$listId'));
  await tester.tap(find.descendant(of: row, matching: find.byIcon(Icons.add)));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('shows tasks cached on the device', (tester) async {
    await _seedCache(
      TodoSnapshot(
        lists: [_list('l1', name: '工作')],
        items: {'a': _item('a', title: '写方案')},
      ),
    );

    await tester.pumpWidget(_page(null));
    await tester.pumpAndSettle();

    expect(find.text('写方案'), findsOneWidget);
    expect(find.text('工作'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('adding a task writes a file on the host', (tester) async {
    await _seedCache(TodoSnapshot(lists: [_list('l1', name: '工作')]));
    final fs = FakeRemoteFs();

    await tester.pumpWidget(_page(fs));
    await tester.pumpAndSettle();

    await _tapAddItem(tester, 'l1');
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '买菜');
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    expect(find.text('买菜'), findsOneWidget);
    final written = fs.files.entries.where(
      (entry) => entry.key.startsWith('$_root/items/'),
    );
    expect(written, isNotEmpty);
    expect(written.single.value, contains('买菜'));
    await _dispose(tester);
  });

  testWidgets('ticking a task pushes done to the host', (tester) async {
    final item = _item('a', title: '跑步');
    await _seedCache(TodoSnapshot(lists: [_list('l1')], items: {'a': item}));
    final fs = FakeRemoteFs();
    fs.put('$_root/lists.json', '{"version":1,"lists":[]}');
    fs.put('$_root/items/a.json', jsonEncode(item.toJson()));

    await tester.pumpWidget(_page(fs));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();

    final raw = fs.files['$_root/items/a.json']!;
    expect(raw, contains('"done":true'));
    await _dispose(tester);
  });

  testWidgets('offline still allows editing and shows a hint', (tester) async {
    await _seedCache(TodoSnapshot(lists: [_list('l1', name: '工作')]));

    await tester.pumpWidget(_page(null));
    await tester.pumpAndSettle();

    expect(find.textContaining('Not connected'), findsOneWidget);

    await _tapAddItem(tester, 'l1');
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '离线记录');
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    expect(find.text('离线记录'), findsOneWidget);
    final cached = await TodoStore(hostId: 'h1').loadCache();
    expect(cached.items.values.single.title, '离线记录');
    await _dispose(tester);
  });

  testWidgets('lists and their tasks render as a tree', (tester) async {
    await _seedCache(
      TodoSnapshot(
        lists: [
          _list('l1', name: '工作'),
          _list('l2', name: '生活'),
        ],
        items: {
          'a': _item('a', title: '工作任务'),
          'b': _item('b', listId: 'l2', title: '生活任务'),
        },
      ),
    );

    await tester.pumpWidget(_page(null));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('todo-list-l1')), findsOneWidget);
    expect(find.byKey(const ValueKey('todo-list-l2')), findsOneWidget);
    expect(find.text('工作任务'), findsOneWidget);
    expect(find.text('生活任务'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('a list can collapse and expand its tasks', (tester) async {
    await _seedCache(
      TodoSnapshot(
        lists: [_list('l1', name: '工作')],
        items: {'a': _item('a', title: '工作任务')},
      ),
    );

    await tester.pumpWidget(_page(null));
    await tester.pumpAndSettle();
    expect(find.text('工作任务'), findsOneWidget);

    final row = find.byKey(const ValueKey('todo-list-l1'));
    await tester.tap(
      find.descendant(of: row, matching: find.byIcon(Icons.expand_more)),
    );
    await tester.pumpAndSettle();
    expect(find.text('工作任务'), findsNothing);

    await tester.tap(
      find.descendant(of: row, matching: find.byIcon(Icons.chevron_right)),
    );
    await tester.pumpAndSettle();
    expect(find.text('工作任务'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('a local host explains that its tasks stay on this device', (
    tester,
  ) async {
    await _seedCache(TodoSnapshot(lists: [_list('l1', name: '工作')]));

    await tester.pumpWidget(_page(null, localOnly: true));
    await tester.pumpAndSettle();

    expect(find.textContaining('stay on this device'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('a remote host does not show the local-only hint', (
    tester,
  ) async {
    await _seedCache(TodoSnapshot(lists: [_list('l1', name: '工作')]));

    await tester.pumpWidget(_page(null));
    await tester.pumpAndSettle();

    expect(find.textContaining('stay on this device'), findsNothing);
    await _dispose(tester);
  });

  testWidgets('floating mode uses the window header instead of an AppBar', (
    tester,
  ) async {
    await _seedCache(TodoSnapshot(lists: [_list('l1', name: '工作')]));

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TodoPage(
            hostName: 'dev',
            store: TodoStore(hostId: 'h1'),
            tunnel: () => null,
            floating: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('To-dos · dev'), findsOneWidget);
    expect(find.byType(AppBar), findsNothing);
    expect(find.byIcon(Icons.sync), findsOneWidget);
    expect(find.byIcon(Icons.playlist_add), findsOneWidget);
    // macOS draws the window controls at the top left; the header must not
    // add a second pair on the right.
    expect(find.byIcon(Icons.remove), findsNothing);
    expect(find.byIcon(Icons.close), findsNothing);
    await _dispose(tester);
  });

  testWidgets('the toolbar sits under the window header', (tester) async {
    await _seedCache(TodoSnapshot(lists: [_list('l1', name: '工作')]));

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TodoPage(
            hostName: 'dev',
            store: TodoStore(hostId: 'h1'),
            tunnel: () => null,
            floating: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final header = find.byType(FloatingWindowHeader);
    final toolbar = find.byKey(const ValueKey('todo-toolbar'));
    expect(header, findsOneWidget);
    expect(toolbar, findsOneWidget);
    // The header keeps only the title; the actions live in their own row.
    expect(
      find.descendant(of: header, matching: find.byIcon(Icons.playlist_add)),
      findsNothing,
    );
    expect(
      find.descendant(of: toolbar, matching: find.byIcon(Icons.playlist_add)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: toolbar, matching: find.byIcon(Icons.sync)),
      findsOneWidget,
    );
    await _dispose(tester);
  });

  testWidgets('floating header actions show no tooltip card on hover', (
    tester,
  ) async {
    await _seedCache(TodoSnapshot(lists: [_list('l1', name: '工作')]));

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TodoPage(
            hostName: 'dev',
            store: TodoStore(hostId: 'h1'),
            tunnel: () => null,
            floating: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);
    await gesture.moveTo(tester.getCenter(find.byIcon(Icons.sync)));
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('Refresh'), findsNothing);
    await _dispose(tester);
  });

  testWidgets('a long item title takes the remaining row width', (
    tester,
  ) async {
    const title = '将langgraph添加进简历并整理相关的面试材料';
    await _seedCache(
      TodoSnapshot(
        lists: [_list('l1', name: '工作')],
        items: {'a': _item('a', title: title)},
      ),
    );

    await tester.pumpWidget(_page(null));
    await tester.pumpAndSettle();

    final titleFinder = find.text(title);
    expect(titleFinder, findsOneWidget);
    // The title must be the flexible part of the row, never squeezed to a
    // one-character column by the trailing menu.
    expect(
      find.ancestor(of: titleFinder, matching: find.byType(Expanded)),
      findsWidgets,
    );
    expect(tester.getSize(titleFinder).width, greaterThan(150));
    await _dispose(tester);
  });

  testWidgets('the item menu opens when its button is tapped', (tester) async {
    await _seedCache(
      TodoSnapshot(
        lists: [_list('l1', name: '工作')],
        items: {'a': _item('a', title: '写方案')},
      ),
    );

    await tester.pumpWidget(_page(null));
    await tester.pumpAndSettle();

    final itemRow = find.byKey(const ValueKey('todo-item-a'));
    expect(find.text('写方案'), findsOneWidget);
    await tester.tap(
      find.descendant(of: itemRow, matching: find.byIcon(Icons.more_vert)),
    );
    await tester.pumpAndSettle();

    expect(find.text('Edit task'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('the list menu opens from the list row', (tester) async {
    await _seedCache(TodoSnapshot(lists: [_list('l1', name: '工作')]));

    await tester.pumpWidget(_page(null));
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('todo-list-l1'));
    await tester.tap(
      find.descendant(of: row, matching: find.byIcon(Icons.more_vert)),
    );
    await tester.pumpAndSettle();

    expect(find.text('Rename list'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
    await _dispose(tester);
  });

  testWidgets('a site is added from a single full URL', (tester) async {
    await tester.pumpWidget(_browserPage(null));
    await tester.pumpAndSettle();

    // 导航页的 ＋ 打开新增对话框。
    await tester.tap(find.byKey(const ValueKey('browser-add-site')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byType(TextField).at(1),
      'https://git.corp.local:8443/grafana/',
    );
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    // 单标签必须靠左（会话页 tag 的行为），不能居中。
    final chip = find.text('git.corp.local:8443');
    expect(chip, findsOneWidget);
    expect(tester.getTopLeft(chip).dx, lessThan(100));

    final sites = await SiteStore(hostId: 'h1').load();
    expect(sites, hasLength(1));
    expect(sites.single.scheme, 'https');
    expect(sites.single.targetHost, 'git.corp.local');
    expect(sites.single.targetPort, 8443);
    expect(sites.single.path, '/grafana/');
    expect(sites.single.localPort, isNotNull);
    await _dispose(tester);
  });

  testWidgets('a scheme-less address defaults to http', (tester) async {
    await tester.pumpWidget(_browserPage(null));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('browser-add-site')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(1), '192.168.1.10:3000');
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    final sites = await SiteStore(hostId: 'h1').load();
    expect(sites.single.scheme, 'http');
    expect(sites.single.targetHost, '192.168.1.10');
    expect(sites.single.targetPort, 3000);
    await _dispose(tester);
  });

  testWidgets('＋ opens the same site in a new tab', (tester) async {
    await tester.pumpWidget(_browserPage(null));
    await tester.pumpAndSettle();

    // 先添加一个站点（自动打开第一个标签）。
    await tester.tap(find.byKey(const ValueKey('browser-add-site')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(1), '192.168.1.10:3000');
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.close), findsOneWidget);

    // ＋ 进入导航页，再点同一个站点：应新开标签而不是切回旧标签。
    await tester.tap(find.byKey(const ValueKey('browser-new-tab')));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ListTile).first);
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.close), findsNWidgets(2));
    await _dispose(tester);
  });

  testWidgets('browser toolbar keeps nav buttons left of the address pill', (
    tester,
  ) async {
    await tester.pumpWidget(_browserPage(null));
    await tester.pumpAndSettle();

    final toolbar = find.byKey(const ValueKey('browser-toolbar'));
    expect(toolbar, findsOneWidget);

    final back = find.descendant(
      of: toolbar,
      matching: find.byIcon(Icons.arrow_back),
    );
    final forward = find.descendant(
      of: toolbar,
      matching: find.byIcon(Icons.arrow_forward),
    );
    final reload = find.descendant(
      of: toolbar,
      matching: find.byIcon(Icons.refresh),
    );
    final address = find.descendant(
      of: toolbar,
      matching: find.byType(TextField),
    );

    expect(back, findsOneWidget);
    expect(forward, findsOneWidget);
    expect(reload, findsOneWidget);
    expect(address, findsOneWidget);

    // Chrome order: ← → ⟳ [address pill].
    final backX = tester.getCenter(back).dx;
    final forwardX = tester.getCenter(forward).dx;
    final reloadX = tester.getCenter(reload).dx;
    final addressLeft = tester.getTopLeft(address).dx;
    expect(backX, lessThan(forwardX));
    expect(forwardX, lessThan(reloadX));
    expect(reloadX, lessThan(addressLeft));

    // The address bar is a pill with a hint and no search icon: the browser
    // only opens saved sites, it does not search.
    expect(
      find.descendant(of: toolbar, matching: find.byIcon(Icons.search)),
      findsNothing,
    );
    expect(find.text('Type a site address'), findsOneWidget);
  });

  testWidgets('a new tab page clears the address bar', (tester) async {
    await tester.pumpWidget(_browserPage(null));
    await tester.pumpAndSettle();

    final omnibox = find.descendant(
      of: find.byKey(const ValueKey('browser-toolbar')),
      matching: find.byType(TextField),
    );
    String address() => tester.widget<TextField>(omnibox).controller!.text;

    await tester.tap(find.byKey(const ValueKey('browser-add-site')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(1), '192.168.1.10:3000');
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();
    expect(address(), 'http://192.168.1.10:3000');

    // ＋ shows the navigation page: the address bar must be empty.
    await tester.tap(find.byKey(const ValueKey('browser-new-tab')));
    await tester.pumpAndSettle();
    expect(address(), isEmpty);
  });

  testWidgets('switching or closing tabs keeps the address bar in sync', (
    tester,
  ) async {
    await tester.pumpWidget(_browserPage(null));
    await tester.pumpAndSettle();

    final omnibox = find.descendant(
      of: find.byKey(const ValueKey('browser-toolbar')),
      matching: find.byType(TextField),
    );
    String address() => tester.widget<TextField>(omnibox).controller!.text;

    Future<void> addSite(String url, String name) async {
      await tester.tap(find.byKey(const ValueKey('browser-add-site')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).at(1), url);
      await tester.enterText(find.byType(TextField).at(2), name);
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
    }

    await addSite('192.168.1.10:3000', 'Grafana');
    await tester.tap(find.byKey(const ValueKey('browser-new-tab')));
    await tester.pumpAndSettle();
    await addSite('192.168.1.11:8888', 'Jupyter');
    expect(address(), 'http://192.168.1.11:8888');

    // Switching to the first tab shows its address.
    await tester.tap(find.text('Grafana'));
    await tester.pumpAndSettle();
    expect(address(), 'http://192.168.1.10:3000');

    // Closing the Jupyter tab keeps Grafana's address.
    await tester.tap(find.byIcon(Icons.close).at(1));
    await tester.pumpAndSettle();
    expect(address(), 'http://192.168.1.10:3000');

    // Closing the last tab returns to the navigation page, empty address bar.
    await tester.tap(find.byIcon(Icons.close).first);
    await tester.pumpAndSettle();
    expect(address(), isEmpty);
  });

  testWidgets('the address pill keeps room on the right for long URLs', (
    tester,
  ) async {
    await tester.pumpWidget(_browserPage(null));
    await tester.pumpAndSettle();

    final field = tester.widget<TextField>(
      find.descendant(
        of: find.byKey(const ValueKey('browser-toolbar')),
        matching: find.byType(TextField),
      ),
    );
    final padding = field.decoration!.contentPadding! as EdgeInsets;
    expect(padding.right, greaterThanOrEqualTo(12));
  });

  testWidgets('open tabs are restored from the synced session', (tester) async {
    final store = SiteStore(hostId: 'h1');
    final a = await store.upsert(
      const SiteEntry(
        id: 'a',
        name: 'Grafana',
        targetHost: '192.168.1.10',
        targetPort: 3000,
      ),
    );
    final b = await store.upsert(
      const SiteEntry(
        id: 'b',
        name: 'Jupyter',
        targetHost: '192.168.1.11',
        targetPort: 8888,
      ),
    );
    await BrowserSessionStore(hostId: 'h1').save(
      BrowserSessionState(
        tabs: [
          BrowserTabState(siteId: a.id, path: '/d/1'),
          BrowserTabState(siteId: b.id),
        ],
        active: 1,
        updatedAt: DateTime.now(),
      ),
    );

    await tester.pumpWidget(_browserPage(null, isLocal: true));
    await tester.pumpAndSettle();

    expect(find.text('Grafana'), findsOneWidget);
    expect(find.text('Jupyter'), findsOneWidget);
    expect(find.byIcon(Icons.close), findsNWidgets(2));
    await _dispose(tester);
  });
}
