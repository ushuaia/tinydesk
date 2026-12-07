import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/data/todo_models.dart';

TodoItem _item(
  String id, {
  String listId = 'l1',
  String title = 'task',
  bool done = false,
  bool deleted = false,
  required String updatedAt,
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
  required String updatedAt,
}) {
  return TodoList(
    id: id,
    name: name,
    deleted: deleted,
    updatedAt: DateTime.parse(updatedAt),
  );
}

void main() {
  test('the newer item wins, from either side', () {
    final local = _item('a', title: 'local', updatedAt: '2026-12-01T10:00:00Z');
    final remote = _item('a', title: 'remote', updatedAt: '2026-12-01T11:00:00Z');

    final merged = mergeItems({local.id: local}, {remote.id: remote});
    expect(merged['a']!.title, 'remote');

    final olderRemote = _item(
      'a',
      title: 'stale',
      updatedAt: '2026-12-01T09:00:00Z',
    );
    final kept = mergeItems({local.id: local}, {olderRemote.id: olderRemote});
    expect(kept['a']!.title, 'local');
  });

  test('items edited on different devices merge without loss', () {
    final mac = _item('a', updatedAt: '2026-12-01T10:00:00Z');
    final phone = _item('b', updatedAt: '2026-12-01T10:05:00Z');

    final merged = mergeItems({mac.id: mac}, {phone.id: phone});
    expect(merged.keys, containsAll(['a', 'b']));
  });

  test('a newer tombstone hides an older edit', () {
    final edited = _item('a', title: 'edited', updatedAt: '2026-12-01T10:00:00Z');
    final deleted = _item(
      'a',
      deleted: true,
      updatedAt: '2026-12-01T11:00:00Z',
    );

    final merged = mergeItems({edited.id: edited}, {deleted.id: deleted});
    expect(merged['a']!.deleted, isTrue);
  });

  test('lists merge per id and the newer rename wins', () {
    final local = [
      _list('l1', name: '工作', updatedAt: '2026-12-01T09:00:00Z'),
    ];
    final remote = [
      _list('l1', name: '工作台', updatedAt: '2026-12-01T10:00:00Z'),
      _list('l2', name: '生活', updatedAt: '2026-12-01T10:00:00Z'),
    ];

    final merged = mergeLists(local, remote);
    expect(merged, hasLength(2));
    expect(merged.firstWhere((l) => l.id == 'l1').name, '工作台');
  });

  test('mutations mark the snapshot dirty', () {
    final snapshot = TodoSnapshot(
      lists: [_list('l1', updatedAt: '2026-12-01T09:00:00Z')],
    );

    final withItem = snapshot.upsertItem(
      _item('a', updatedAt: '2026-12-01T10:00:00Z'),
    );
    expect(withItem.items['a'], isNotNull);
    expect(withItem.dirtyIds, contains('a'));

    final renamed = withItem.upsertList(
      _list('l1', name: '新的', updatedAt: '2026-12-01T10:00:00Z'),
    );
    expect(renamed.listsDirty, isTrue);
    expect(renamed.lists.single.name, '新的');
  });

  test('deleting a list soft-deletes its items too', () {
    final snapshot = TodoSnapshot(
      lists: [_list('l1', updatedAt: '2026-12-01T09:00:00Z')],
      items: {
        'a': _item('a', updatedAt: '2026-12-01T09:00:00Z'),
        'b': _item('b', listId: 'l2', updatedAt: '2026-12-01T09:00:00Z'),
      },
    );

    final deleted = snapshot.removeList('l1', at: DateTime.parse('2026-12-01T12:00:00Z'));
    expect(deleted.lists.single.deleted, isTrue);
    expect(deleted.items['a']!.deleted, isTrue);
    expect(deleted.items['b']!.deleted, isFalse);
    expect(deleted.dirtyIds, containsAll(['a']));
  });

  test('cache JSON round-trips dirty state and remote mtimes', () {
    final snapshot = TodoSnapshot(
      lists: [_list('l1', updatedAt: '2026-12-01T09:00:00Z')],
      items: {'a': _item('a', updatedAt: '2026-12-01T10:00:00Z')},
      dirtyIds: {'a'},
      listsDirty: true,
      remoteMtimes: {'a': 1234, 'b': null},
      lastSyncedAt: DateTime.parse('2026-12-01T11:00:00Z'),
    );

    final restored = TodoSnapshot.fromJson(snapshot.toJson());
    expect(restored.items['a']!.title, 'task');
    expect(restored.dirtyIds, {'a'});
    expect(restored.listsDirty, isTrue);
    expect(restored.remoteMtimes['a'], 1234);
    expect(restored.remoteMtimes['b'], isNull);
    expect(restored.lastSyncedAt, DateTime.parse('2026-12-01T11:00:00Z'));
  });

  test('active items are grouped: open first, newest first', () {
    final snapshot = TodoSnapshot(
      items: {
        'done': _item('done', done: true, updatedAt: '2026-12-01T11:00:00Z'),
        'old': _item('old', updatedAt: '2026-12-01T09:00:00Z'),
        'new': _item('new', updatedAt: '2026-12-01T10:00:00Z'),
        'deleted': _item(
          'deleted',
          deleted: true,
          updatedAt: '2026-12-01T12:00:00Z',
        ),
        'other': _item('other', listId: 'l2', updatedAt: '2026-12-01T12:00:00Z'),
      },
    );

    final active = snapshot.activeItems('l1').map((i) => i.id).toList();
    expect(active, ['new', 'old', 'done']);
  });
}
