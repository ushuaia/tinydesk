import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../ssh/remote_store.dart';
import '../ssh/tunnel_session.dart';
import 'remote_file.dart';
import 'todo_models.dart';

/// One host's todo data: a device-local cache plus merge sync with the
/// host's `$HOME/.tinydesk/todolist/` folder.
///
/// Remote layout:
/// - `lists.json` — all lists, soft deletes included
/// - `items/<id>.json` — one file per item
///
/// Item files make concurrent edits on different devices merge per item
/// instead of overwriting a whole list. There is no dirty queue on the
/// server: every sync is pull-merge-push, so offline edits catch up by
/// themselves.
class TodoStore {
  TodoStore({required this.hostId, this.rootSuffix = '.tinydesk/todolist'});

  final String hostId;
  final String rootSuffix;

  static const _cachePrefix = 'todo.snapshot.v1.';
  static const _listsFile = 'lists.json';
  static const _itemsDir = 'items';

  /// Loads the last snapshot for instant display before any network call.
  Future<TodoSnapshot> loadCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_cachePrefix$hostId');
      if (raw == null || raw.isEmpty) return const TodoSnapshot();
      return TodoSnapshot.fromJson(jsonDecode(raw));
    } catch (_) {
      return const TodoSnapshot();
    }
  }

  Future<void> saveCache(TodoSnapshot snapshot) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '$_cachePrefix$hostId',
      jsonEncode(snapshot.toJson()),
    );
  }

  /// Pulls the host's files, merges them with [local], pushes anything the
  /// host is missing or older, and returns the merged snapshot.
  ///
  /// Throws when the host cannot be reached or its files cannot be read
  /// (dropped link, busy SFTP); individual unreadable or corrupt item files
  /// are skipped so one bad file cannot block the list.
  Future<TodoSnapshot> sync(TunnelSession session, TodoSnapshot local) async {
    // `~/.tinydesk` may not exist yet and SFTP mkdir does not create parents.
    final root = await ensureRemoteDir(session, rootSuffix);
    final itemsDir = '$root/$_itemsDir';
    await session.createDirectory(itemsDir);

    final lists = await _syncLists(session, root, local.lists);
    final merged = await _syncItems(session, itemsDir, local);

    return merged.copyWith(
      lists: lists,
      listsDirty: false,
      lastSyncedAt: DateTime.now(),
    );
  }

  Future<List<TodoList>> _syncLists(
    TunnelSession session,
    String root,
    List<TodoList> local,
  ) async {
    final path = '$root/$_listsFile';
    List<TodoList> remote = const [];
    var remoteExists = false;
    // Missing file -> no remote lists yet. A transport failure throws, so an
    // unknown remote is never overwritten with this device's stale copy.
    final raw = await readRemoteText(session, path);
    if (raw != null) {
      try {
        remote = _decodeLists(raw);
        remoteExists = true;
      } catch (_) {
        // Corrupt or unrecognised (e.g. a newer version's schema) file: do
        // not overwrite it; keep the local lists for this round.
        return List.of(local);
      }
    }
    final merged = mergeLists(local, remote);
    if (!remoteExists || !_sameLists(remote, merged)) {
      await session.writeText(
        path,
        jsonEncode({
          'version': 1,
          'lists': [for (final list in merged) list.toJson()],
        }),
      );
    }
    return merged;
  }

  Future<TodoSnapshot> _syncItems(
    TunnelSession session,
    String itemsDir,
    TodoSnapshot local,
  ) async {
    final items = Map<String, TodoItem>.of(local.items);
    final dirty = {...local.dirtyIds};
    final mtimes = Map<String, int?>.of(local.remoteMtimes);

    final remoteFiles = <String, RemoteFile>{};
    // A failed listing leaves the remote item set unknown: let it throw so
    // the caller retries later instead of pushing dirty items over files it
    // has never compared against.
    for (final file in await session.listDirectory(itemsDir)) {
      if (file.isDirectory || !file.name.endsWith('.json')) continue;
      remoteFiles[file.name] = file;
    }

    for (final entry in remoteFiles.entries) {
      final id = entry.key.substring(0, entry.key.length - '.json'.length);
      final mtime = entry.value.modifiedAt?.millisecondsSinceEpoch;
      final knownMtime = mtimes[id];
      final localItem = items[id];
      final changed =
          localItem == null ||
          knownMtime == null ||
          mtime == null ||
          knownMtime != mtime;
      if (!changed) continue;

      TodoItem? remote;
      try {
        remote = TodoItem.fromJson(
          jsonDecode(await session.readText(entry.value.path)),
        );
      } catch (_) {
        continue; // Corrupt file: leave the local copy untouched.
      }
      if (remote == null) continue;

      if (localItem == null || _remoteWins(remote, localItem)) {
        items[id] = remote;
        dirty.remove(id);
      } else if (localItem.updatedAt.isAfter(remote.updatedAt)) {
        // A local edit survived an earlier failed push; retry it.
        dirty.add(id);
      }
      mtimes[id] = mtime;
    }

    for (final id in dirty.toList()) {
      final item = items[id];
      if (item == null) {
        dirty.remove(id);
        continue;
      }
      await session.writeText('$itemsDir/$id.json', jsonEncode(item.toJson()));
      dirty.remove(id);
      // The file changed underneath us; re-read it next round.
      mtimes[id] = null;
    }

    return local.copyWith(items: items, dirtyIds: dirty, remoteMtimes: mtimes);
  }

  bool _remoteWins(TodoItem remote, TodoItem local) {
    if (remote.updatedAt.isAfter(local.updatedAt)) return true;
    return remote.updatedAt == local.updatedAt &&
        remote.deleted &&
        !local.deleted;
  }

  List<TodoList> _decodeLists(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw const FormatException('todolist lists.json is not an object');
    }
    final rawLists = decoded['lists'];
    if (rawLists is! List) {
      throw const FormatException('todolist lists.json has no lists array');
    }
    return [for (final entry in rawLists) ?TodoList.fromJson(entry)];
  }

  bool _sameLists(List<TodoList> a, List<TodoList> b) {
    String canonical(List<TodoList> lists) {
      final sorted = [...lists]..sort((x, y) => x.id.compareTo(y.id));
      return jsonEncode([for (final list in sorted) list.toJson()]);
    }

    return canonical(a) == canonical(b);
  }
}
