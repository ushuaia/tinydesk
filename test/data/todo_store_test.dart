import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/data/remote_file.dart';
import 'package:tinydesk/data/todo_models.dart';
import 'package:tinydesk/data/todo_store.dart';

import '../support/fake_remote_fs.dart';

const _root = '/home/test/.tinydesk/todolist';

TodoItem _item(
  String id, {
  String listId = 'l1',
  String title = 'task',
  bool done = false,
  bool deleted = false,
  String updatedAt = '2026-12-01T10:00:00Z',
}) {
  return TodoItem(
    id: id,
    listId: listId,
    title: title,
    done: done,
    deleted: deleted,
    createdAt: DateTime.parse('2026-12-01T00:00:00Z'),
    updatedAt: DateTime.parse(updatedAt),
  );
}

TodoList _list(
  String id, {
  String name = 'list',
  bool deleted = false,
  String updatedAt = '2026-12-01T10:00:00Z',
}) {
  return TodoList(
    id: id,
    name: name,
    deleted: deleted,
    updatedAt: DateTime.parse(updatedAt),
  );
}

String _listsJson(List<TodoList> lists) => jsonEncode({
  'version': 1,
  'lists': [for (final l in lists) l.toJson()],
});

String _itemJson(TodoItem item) => jsonEncode(item.toJson());

class _UnreadableListsFs extends FakeRemoteFs {
  @override
  Future<String> readText(String path) async {
    if (path.endsWith('/lists.json')) throw StateError('sftp busy');
    return super.readText(path);
  }
}

class _UnreadableItemsFs extends FakeRemoteFs {
  @override
  Future<List<RemoteFile>> listDirectory(String path) async {
    if (path.endsWith('/items')) throw StateError('sftp busy');
    return super.listDirectory(path);
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('pulls remote lists and items into an empty local snapshot', () async {
    final fs = FakeRemoteFs();
    fs.put('$_root/lists.json', _listsJson([_list('l1', name: '工作')]));
    fs.put('$_root/items/a.json', _itemJson(_item('a', title: '写方案')));

    final synced = await TodoStore(hostId: 'h1').sync(fs, const TodoSnapshot());

    expect(synced.lists.single.name, '工作');
    expect(synced.items['a']!.title, '写方案');
    expect(synced.dirtyIds, isEmpty);
    expect(fs.writes, 0);
  });

  test('pushes a dirty local item to the host', () async {
    final fs = FakeRemoteFs();
    final local = TodoSnapshot(
      items: {'a': _item('a', title: '本地新增')},
      dirtyIds: {'a'},
    );

    final synced = await TodoStore(hostId: 'h1').sync(fs, local);

    final raw = fs.files['$_root/items/a.json'];
    expect(raw, isNotNull);
    expect((jsonDecode(raw!) as Map)['title'], '本地新增');
    expect(synced.dirtyIds, isEmpty);
  });

  test('a newer remote item wins and clears the dirty flag', () async {
    final fs = FakeRemoteFs();
    fs.put(
      '$_root/items/a.json',
      _itemJson(_item('a', title: '手机上改的', updatedAt: '2026-12-01T11:00:00Z')),
    );
    final local = TodoSnapshot(
      items: {'a': _item('a', title: 'Mac 上的旧值')},
      dirtyIds: {'a'},
    );

    final synced = await TodoStore(hostId: 'h1').sync(fs, local);

    expect(synced.items['a']!.title, '手机上改的');
    expect(synced.dirtyIds, isEmpty);
  });

  test('a newer local edit is pushed over an older remote file', () async {
    final fs = FakeRemoteFs();
    fs.put(
      '$_root/items/a.json',
      _itemJson(_item('a', title: '旧值', updatedAt: '2026-12-01T09:00:00Z')),
    );
    final local = TodoSnapshot(
      items: {'a': _item('a', title: '新值', updatedAt: '2026-12-01T10:00:00Z')},
      dirtyIds: {'a'},
    );

    final synced = await TodoStore(hostId: 'h1').sync(fs, local);

    final raw = fs.files['$_root/items/a.json'];
    expect((jsonDecode(raw!) as Map)['title'], '新值');
    expect(synced.items['a']!.title, '新值');
    expect(synced.dirtyIds, isEmpty);
  });

  test('a deletion tombstone is pushed', () async {
    final fs = FakeRemoteFs();
    final local = TodoSnapshot(
      items: {'a': _item('a', deleted: true)},
      dirtyIds: {'a'},
    );

    await TodoStore(hostId: 'h1').sync(fs, local);

    final raw = fs.files['$_root/items/a.json'];
    expect((jsonDecode(raw!) as Map)['deleted'], isTrue);
  });

  test('an unchanged remote file is not read again', () async {
    final fs = FakeRemoteFs();
    fs.put('$_root/items/a.json', _itemJson(_item('a')));
    final store = TodoStore(hostId: 'h1');

    final first = await store.sync(fs, const TodoSnapshot());
    final readsAfterFirst = fs.reads;
    final second = await store.sync(fs, first);

    // Only lists.json is re-read; the item file mtime did not change.
    expect(fs.reads - readsAfterFirst, 1);
    expect(second.items['a']!.title, 'task');
  });

  test('a locally renamed list is written to the host', () async {
    final fs = FakeRemoteFs();
    fs.put('$_root/lists.json', _listsJson([_list('l1', name: '旧名')]));
    final local = TodoSnapshot(
      lists: [_list('l1', name: '新名', updatedAt: '2026-12-01T11:00:00Z')],
      listsDirty: true,
    );

    final synced = await TodoStore(hostId: 'h1').sync(fs, local);

    final decoded = jsonDecode(fs.files['$_root/lists.json']!) as Map;
    final lists = decoded['lists'] as List;
    expect((lists.single as Map)['name'], '新名');
    expect(synced.listsDirty, isFalse);
  });

  test('a corrupt item file is skipped without failing the sync', () async {
    final fs = FakeRemoteFs();
    fs.put('$_root/items/bad.json', 'not-a-json');
    fs.put('$_root/items/a.json', _itemJson(_item('a')));

    final synced = await TodoStore(hostId: 'h1').sync(fs, const TodoSnapshot());

    expect(synced.items['a'], isNotNull);
    expect(synced.items.containsKey('bad'), isFalse);
  });

  test('the local cache survives a restart', () async {
    final snapshot = TodoSnapshot(
      lists: [_list('l1', name: '工作')],
      items: {'a': _item('a', title: '缓存')},
      dirtyIds: {'a'},
      remoteMtimes: {'a': 42},
      lastSyncedAt: DateTime.parse('2026-12-01T11:00:00Z'),
    );
    await TodoStore(hostId: 'h1').saveCache(snapshot);

    final restored = await TodoStore(hostId: 'h1').loadCache();

    expect(restored.lists.single.name, '工作');
    expect(restored.items['a']!.title, '缓存');
    expect(restored.dirtyIds, {'a'});
    expect(restored.remoteMtimes['a'], 42);
  });

  test('a lists read failure aborts instead of overwriting the host', () async {
    final fs = _UnreadableListsFs();
    fs.put('$_root/lists.json', _listsJson([_list('remote', name: '远端')]));
    final local = TodoSnapshot(lists: [_list('local', name: '本地')]);

    await expectLater(
      TodoStore(hostId: 'h1').sync(fs, local),
      throwsA(isA<StateError>()),
    );

    expect(fs.files['$_root/lists.json'], contains('"id":"remote"'));
  });

  test('an items listing failure does not push dirty items', () async {
    final fs = _UnreadableItemsFs();
    fs.put(
      '$_root/items/a.json',
      _itemJson(_item('a', title: '远端新值', updatedAt: '2026-12-01T12:00:00Z')),
    );
    final local = TodoSnapshot(
      items: {'a': _item('a', title: '本地旧值')},
      dirtyIds: {'a'},
    );

    await expectLater(
      TodoStore(hostId: 'h1').sync(fs, local),
      throwsA(isA<StateError>()),
    );

    expect(fs.files['$_root/items/a.json'], contains('远端新值'));
  });

  test('an unrecognised lists schema is left untouched', () async {
    final fs = FakeRemoteFs();
    fs.put('$_root/lists.json', '{"version":99,"lists":"future"}');
    final local = TodoSnapshot(lists: [_list('local', name: '本地')]);

    final synced = await TodoStore(hostId: 'h1').sync(fs, local);

    expect(fs.files['$_root/lists.json'], '{"version":99,"lists":"future"}');
    expect(synced.lists.map((l) => l.id), ['local']);
  });
}
