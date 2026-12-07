import 'dart:math';

/// One todo list on a host.
class TodoList {
  const TodoList({
    required this.id,
    required this.name,
    this.order = 0,
    this.deleted = false,
    required this.updatedAt,
  });

  final String id;
  final String name;
  final int order;

  /// Soft delete: the entry survives so an offline device that still has the
  /// list cannot resurrect it.
  final bool deleted;
  final DateTime updatedAt;

  TodoList copyWith({
    String? name,
    int? order,
    bool? deleted,
    DateTime? updatedAt,
  }) {
    return TodoList(
      id: id,
      name: name ?? this.name,
      order: order ?? this.order,
      deleted: deleted ?? this.deleted,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'order': order,
    'deleted': deleted,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  static TodoList? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final name = raw['name'];
    final updated = DateTime.tryParse('${raw['updatedAt'] ?? ''}');
    if (id is! String || id.isEmpty || name is! String || updated == null) {
      return null;
    }
    return TodoList(
      id: id,
      name: name,
      order: raw['order'] is int ? raw['order'] as int : 0,
      deleted: raw['deleted'] == true,
      updatedAt: updated,
    );
  }
}

/// One todo item. Stored as its own file on the host, which is what makes
/// concurrent edits on different devices merge cleanly.
class TodoItem {
  const TodoItem({
    required this.id,
    required this.listId,
    required this.title,
    this.note = '',
    this.done = false,
    this.due,
    required this.createdAt,
    required this.updatedAt,
    this.deleted = false,
  });

  final String id;
  final String listId;
  final String title;
  final String note;
  final bool done;

  /// Date-only deadline, stored at UTC midnight.
  final DateTime? due;
  final DateTime createdAt;
  final DateTime updatedAt;
  final bool deleted;

  TodoItem copyWith({
    String? listId,
    String? title,
    String? note,
    bool? done,
    DateTime? due,
    bool clearDue = false,
    DateTime? updatedAt,
    bool? deleted,
  }) {
    return TodoItem(
      id: id,
      listId: listId ?? this.listId,
      title: title ?? this.title,
      note: note ?? this.note,
      done: done ?? this.done,
      due: clearDue ? null : (due ?? this.due),
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      deleted: deleted ?? this.deleted,
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'listId': listId,
    'title': title,
    'note': note,
    'done': done,
    'due': due?.toUtc().toIso8601String(),
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'deleted': deleted,
  };

  static TodoItem? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final listId = raw['listId'];
    final title = raw['title'];
    final created = DateTime.tryParse('${raw['createdAt'] ?? ''}');
    final updated = DateTime.tryParse('${raw['updatedAt'] ?? ''}');
    if (id is! String ||
        id.isEmpty ||
        listId is! String ||
        listId.isEmpty ||
        title is! String ||
        created == null ||
        updated == null) {
      return null;
    }
    return TodoItem(
      id: id,
      listId: listId,
      title: title,
      note: raw['note'] is String ? raw['note'] as String : '',
      done: raw['done'] == true,
      due: DateTime.tryParse('${raw['due'] ?? ''}'),
      createdAt: created,
      updatedAt: updated,
      deleted: raw['deleted'] == true,
    );
  }
}

/// Device-local view of one host's todo data plus the bookkeeping the sync
/// needs (dirty ids, last seen remote mtimes).
class TodoSnapshot {
  const TodoSnapshot({
    this.lists = const [],
    this.items = const {},
    this.dirtyIds = const {},
    this.listsDirty = false,
    this.remoteMtimes = const {},
    this.lastSyncedAt,
  });

  final List<TodoList> lists;
  final Map<String, TodoItem> items;

  /// Item ids changed locally and not yet confirmed written to the host.
  final Set<String> dirtyIds;
  final bool listsDirty;

  /// Last server mtime (ms) per item file, so unchanged files are not
  /// re-read on every sync.
  final Map<String, int?> remoteMtimes;
  final DateTime? lastSyncedAt;

  List<TodoList> get activeLists {
    final out = lists.where((list) => !list.deleted).toList()
      ..sort((a, b) {
        final byOrder = a.order.compareTo(b.order);
        return byOrder != 0 ? byOrder : a.id.compareTo(b.id);
      });
    return out;
  }

  /// Items of one list, open ones first, newest update first.
  List<TodoItem> activeItems(String listId) {
    final out =
        items.values
            .where((item) => item.listId == listId && !item.deleted)
            .toList()
          ..sort((a, b) {
            if (a.done != b.done) return a.done ? 1 : -1;
            final byUpdate = b.updatedAt.compareTo(a.updatedAt);
            return byUpdate != 0 ? byUpdate : a.id.compareTo(b.id);
          });
    return out;
  }

  TodoSnapshot upsertItem(TodoItem item) {
    final next = Map<String, TodoItem>.of(items)..[item.id] = item;
    return TodoSnapshot(
      lists: lists,
      items: next,
      dirtyIds: {...dirtyIds, item.id},
      listsDirty: listsDirty,
      remoteMtimes: remoteMtimes,
      lastSyncedAt: lastSyncedAt,
    );
  }

  TodoSnapshot removeItem(String id, {required DateTime at}) {
    final item = items[id];
    if (item == null) return this;
    return upsertItem(item.copyWith(deleted: true, updatedAt: at));
  }

  TodoSnapshot upsertList(TodoList list) {
    final next = List<TodoList>.of(lists);
    final index = next.indexWhere((item) => item.id == list.id);
    if (index >= 0) {
      next[index] = list;
    } else {
      next.add(list);
    }
    return TodoSnapshot(
      lists: next,
      items: items,
      dirtyIds: dirtyIds,
      listsDirty: true,
      remoteMtimes: remoteMtimes,
      lastSyncedAt: lastSyncedAt,
    );
  }

  /// Soft-deletes the list and everything inside it, so other devices drop
  /// both even while offline.
  TodoSnapshot removeList(String id, {required DateTime at}) {
    final next = List<TodoList>.of(lists);
    final index = next.indexWhere((item) => item.id == id);
    if (index < 0) return this;
    next[index] = next[index].copyWith(deleted: true, updatedAt: at);

    final nextItems = Map<String, TodoItem>.of(items);
    final dirty = {...dirtyIds};
    for (final entry in items.entries) {
      if (entry.value.listId != id || entry.value.deleted) continue;
      nextItems[entry.key] = entry.value.copyWith(deleted: true, updatedAt: at);
      dirty.add(entry.key);
    }
    return TodoSnapshot(
      lists: next,
      items: nextItems,
      dirtyIds: dirty,
      listsDirty: true,
      remoteMtimes: remoteMtimes,
      lastSyncedAt: lastSyncedAt,
    );
  }

  TodoSnapshot copyWith({
    List<TodoList>? lists,
    Map<String, TodoItem>? items,
    Set<String>? dirtyIds,
    bool? listsDirty,
    Map<String, int?>? remoteMtimes,
    DateTime? lastSyncedAt,
  }) {
    return TodoSnapshot(
      lists: lists ?? this.lists,
      items: items ?? this.items,
      dirtyIds: dirtyIds ?? this.dirtyIds,
      listsDirty: listsDirty ?? this.listsDirty,
      remoteMtimes: remoteMtimes ?? this.remoteMtimes,
      lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
    );
  }

  Map<String, Object?> toJson() => {
    'lists': [for (final list in lists) list.toJson()],
    'items': [for (final item in items.values) item.toJson()],
    'dirtyIds': dirtyIds.toList(),
    'listsDirty': listsDirty,
    'remoteMtimes': remoteMtimes,
    'lastSyncedAt': lastSyncedAt?.toUtc().toIso8601String(),
  };

  static TodoSnapshot fromJson(Object? raw) {
    if (raw is! Map) return const TodoSnapshot();
    final lists = <TodoList>[];
    final rawLists = raw['lists'];
    if (rawLists is List) {
      for (final entry in rawLists) {
        final parsed = TodoList.fromJson(entry);
        if (parsed != null) lists.add(parsed);
      }
    }
    final items = <String, TodoItem>{};
    final rawItems = raw['items'];
    if (rawItems is List) {
      for (final entry in rawItems) {
        final parsed = TodoItem.fromJson(entry);
        if (parsed != null) items[parsed.id] = parsed;
      }
    }
    final dirty = <String>{};
    final rawDirty = raw['dirtyIds'];
    if (rawDirty is List) {
      dirty.addAll(rawDirty.whereType<String>());
    }
    final mtimes = <String, int?>{};
    final rawMtimes = raw['remoteMtimes'];
    if (rawMtimes is Map) {
      rawMtimes.forEach((key, value) {
        if (key is String) mtimes[key] = value is int ? value : null;
      });
    }
    return TodoSnapshot(
      lists: lists,
      items: items,
      dirtyIds: dirty,
      listsDirty: raw['listsDirty'] == true,
      remoteMtimes: mtimes,
      lastSyncedAt: DateTime.tryParse('${raw['lastSyncedAt'] ?? ''}'),
    );
  }
}

/// Per-id merge: the newer `updatedAt` wins; a tombstone wins ties.
List<TodoList> mergeLists(List<TodoList> local, List<TodoList> remote) {
  final merged = <String, TodoList>{};
  for (final list in [...local, ...remote]) {
    final existing = merged[list.id];
    if (existing == null || _listWins(list, existing)) {
      merged[list.id] = list;
    }
  }
  final out = merged.values.toList()
    ..sort((a, b) {
      final byOrder = a.order.compareTo(b.order);
      return byOrder != 0 ? byOrder : a.id.compareTo(b.id);
    });
  return out;
}

bool _listWins(TodoList candidate, TodoList current) {
  if (candidate.updatedAt.isAfter(current.updatedAt)) return true;
  return candidate.updatedAt == current.updatedAt &&
      candidate.deleted &&
      !current.deleted;
}

Map<String, TodoItem> mergeItems(
  Map<String, TodoItem> local,
  Map<String, TodoItem> remote,
) {
  final merged = Map<String, TodoItem>.of(local);
  remote.forEach((id, item) {
    final existing = merged[id];
    if (existing == null || _itemWins(item, existing)) {
      merged[id] = item;
    }
  });
  return merged;
}

bool _itemWins(TodoItem candidate, TodoItem current) {
  if (candidate.updatedAt.isAfter(current.updatedAt)) return true;
  return candidate.updatedAt == current.updatedAt &&
      candidate.deleted &&
      !current.deleted;
}

final _random = Random();

/// Client-side ids: unique across devices without coordination.
String newTodoId(String prefix) {
  final micros = DateTime.now().microsecondsSinceEpoch;
  final salt = _random.nextInt(1 << 32).toRadixString(36);
  return '${prefix}_${micros.toRadixString(36)}$salt';
}

/// Today at UTC midnight, used for date-only due dates.
DateTime utcDate(DateTime value) =>
    DateTime.utc(value.year, value.month, value.day);
