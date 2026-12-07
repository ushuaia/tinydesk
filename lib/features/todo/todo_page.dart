import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/app_language.dart';
import '../../data/todo_models.dart';
import '../../data/todo_store.dart';
import '../../ssh/tunnel_session.dart';
import '../workspace/floating_window_header.dart';

/// Per-host todo page. Data lives in the host's
/// `$HOME/.tinydesk/todolist/` folder so every device that connects to the
/// same host sees and edits the same lists.
class TodoPage extends StatefulWidget {
  const TodoPage({
    super.key,
    required this.hostName,
    required this.store,
    required this.tunnel,
    this.localOnly = false,
    this.floating = false,
  });

  final String hostName;
  final TodoStore store;

  /// The app's own machine ("本机"): its folder is not reachable from other
  /// devices, so the page explains that these tasks do not travel.
  final bool localOnly;

  /// Rendered inside the floating window: the host supplies the window header,
  /// so no Scaffold/AppBar is drawn here.
  final bool floating;

  /// The host's current tunnel, or null while it is not connected. Resolved
  /// on every operation so an automatic reconnect never leaves the page on a
  /// dead session.
  final TunnelSession? Function() tunnel;

  @override
  State<TodoPage> createState() => _TodoPageState();
}

class _TodoPageState extends State<TodoPage> {
  TodoSnapshot _snapshot = const TodoSnapshot();
  final Set<String> _collapsed = {};
  bool _loaded = false;
  bool _syncing = false;
  bool _syncAgain = false;
  bool? _online;
  bool _syncFailed = false;
  int _localVersion = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => _requestSync());
    unawaited(_boot());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _boot() async {
    final cached = await widget.store.loadCache();
    if (!mounted) return;
    setState(() {
      _snapshot = cached;
      _loaded = true;
    });
    unawaited(_sync());
  }

  void _requestSync() {
    if (_syncing) {
      _syncAgain = true;
      return;
    }
    unawaited(_sync());
  }

  Future<void> _sync() async {
    if (_syncing) {
      _syncAgain = true;
      return;
    }
    final tunnel = widget.tunnel();
    if (tunnel == null) {
      if (mounted) {
        setState(() {
          _online = false;
          _syncFailed = false;
        });
      }
      return;
    }
    _syncing = true;
    final version = _localVersion;
    try {
      final merged = await widget.store.sync(tunnel, _snapshot);
      if (!mounted) return;
      final next = version == _localVersion
          ? merged
          : _mergeEditsMadeDuringSync(merged);
      setState(() {
        _snapshot = next;
        _online = true;
        _syncFailed = false;
      });
      await widget.store.saveCache(next);
    } catch (_) {
      if (mounted) {
        setState(() {
          _online = true;
          _syncFailed = true;
        });
      }
    } finally {
      _syncing = false;
      if (_syncAgain) {
        _syncAgain = false;
        _requestSync();
      }
    }
  }

  /// Edits made while the network round-trip was in flight must survive the
  /// merged result that was based on an older local snapshot.
  TodoSnapshot _mergeEditsMadeDuringSync(TodoSnapshot merged) {
    final current = _snapshot;
    return current.copyWith(
      lists: mergeLists(current.lists, merged.lists),
      items: mergeItems(current.items, merged.items),
      dirtyIds: {...current.dirtyIds, ...merged.dirtyIds},
      remoteMtimes: merged.remoteMtimes,
      lastSyncedAt: merged.lastSyncedAt,
    );
  }

  void _mutate(TodoSnapshot Function(TodoSnapshot) change) {
    _localVersion++;
    final next = change(_snapshot);
    setState(() {
      _snapshot = next;
    });
    unawaited(widget.store.saveCache(next));
    _requestSync();
  }

  Future<void> _addItem(TodoList list) async {
    final draft = await showDialog<_ItemDraft>(
      context: context,
      builder: (_) => const _ItemDialog(),
    );
    if (draft == null || !mounted) return;
    final now = DateTime.now();
    final item = TodoItem(
      id: newTodoId('t'),
      listId: list.id,
      title: draft.title,
      note: draft.note,
      due: draft.due,
      createdAt: now,
      updatedAt: now,
    );
    _collapsed.remove(list.id);
    _mutate((snapshot) => snapshot.upsertItem(item));
  }

  Future<void> _editItem(TodoItem item) async {
    final draft = await showDialog<_ItemDraft>(
      context: context,
      builder: (_) => _ItemDialog(item: item),
    );
    if (draft == null || !mounted) return;
    _mutate(
      (snapshot) => snapshot.upsertItem(
        item.copyWith(
          title: draft.title,
          note: draft.note,
          due: draft.due,
          clearDue: draft.due == null,
          updatedAt: DateTime.now(),
        ),
      ),
    );
  }

  void _toggleItem(TodoItem item, bool done) {
    _mutate(
      (snapshot) => snapshot.upsertItem(
        item.copyWith(done: done, updatedAt: DateTime.now()),
      ),
    );
  }

  Future<void> _deleteItem(TodoItem item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(AppL10n.t.todoDeleteItemTitle),
        content: Text(AppL10n.t.todoDeleteItemBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(AppL10n.t.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(AppL10n.t.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    _mutate((snapshot) => snapshot.removeItem(item.id, at: DateTime.now()));
  }

  Future<void> _addList() async {
    final name = await _askListName(AppL10n.t.todoNewList);
    if (name == null || !mounted) return;
    final now = DateTime.now();
    final list = TodoList(
      id: newTodoId('l'),
      name: name,
      order: _snapshot.activeLists.length,
      updatedAt: now,
    );
    _collapsed.remove(list.id);
    _mutate((snapshot) => snapshot.upsertList(list));
  }

  Future<void> _renameList(TodoList list) async {
    final name = await _askListName(
      AppL10n.t.todoRenameList,
      initial: list.name,
    );
    if (name == null || !mounted) return;
    _mutate(
      (snapshot) => snapshot.upsertList(
        list.copyWith(name: name, updatedAt: DateTime.now()),
      ),
    );
  }

  Future<void> _deleteList(TodoList list) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(AppL10n.t.todoDeleteListTitle),
        content: Text(AppL10n.t.todoDeleteListBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(AppL10n.t.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(AppL10n.t.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    _collapsed.remove(list.id);
    _mutate((snapshot) => snapshot.removeList(list.id, at: DateTime.now()));
  }

  Future<String?> _askListName(String title, {String initial = ''}) {
    return showDialog<String>(
      context: context,
      builder: (_) => _NameDialog(title: title, initial: initial),
    );
  }

  String? get _statusText {
    if (_syncFailed) return AppL10n.t.todoSyncFailed;
    if (_online == false) return AppL10n.t.todoOffline;
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final body = !_loaded
        ? const Center(child: CircularProgressIndicator())
        : Column(
            children: [
              if (widget.localOnly) _localOnlyBanner(context),
              Expanded(
                child: _snapshot.activeLists.isEmpty
                    ? _emptyState()
                    : _listsTree(),
              ),
            ],
          );

    if (widget.floating) {
      final scheme = Theme.of(context).colorScheme;
      return Material(
        child: Column(
          children: [
            FloatingWindowHeader(
              leadingInset: Platform.isMacOS ? 88 : 0,
              leadingIcon: Icons.checklist,
              title: '${AppL10n.t.todoTitle} · ${widget.hostName}',
            ),
            Container(
              key: const ValueKey('todo-toolbar'),
              height: 44,
              decoration: BoxDecoration(
                color: scheme.surface,
                border: Border(
                  bottom: BorderSide(color: scheme.outlineVariant, width: 0.5),
                ),
              ),
              child: Row(
                children: [
                  const Spacer(),
                  ..._actions(compact: true),
                  const SizedBox(width: 8),
                ],
              ),
            ),
            Expanded(child: body),
          ],
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('${AppL10n.t.todoTitle} · ${widget.hostName}'),
            if (_statusText case final status?)
              Text(
                status,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: _syncFailed
                      ? Theme.of(context).colorScheme.error
                      : Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
        actions: [..._actions(), const SizedBox(width: 4)],
      ),
      body: body,
    );
  }

  /// Keeps every floating-toolbar button at the same compact circular hover
  /// size, so the highlight stays inside the 44px row instead of clipping
  /// against the window edge as a grey block.
  ButtonStyle get _compactIconStyle => IconButton.styleFrom(
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    minimumSize: const Size(36, 36),
    padding: EdgeInsets.zero,
    shape: const CircleBorder(),
  );

  List<Widget> _actions({bool compact = false}) {
    final style = compact ? _compactIconStyle : null;
    // Material tooltips paint a stray grey card over the window header
    // (see 569e34c); the icons already highlight on hover.
    return [
      IconButton(
        onPressed: () => unawaited(_addList()),
        icon: const Icon(Icons.playlist_add),
        iconSize: 20,
        tooltip: compact ? '' : AppL10n.t.todoNewList,
        style: style,
      ),
      IconButton(
        onPressed: _requestSync,
        icon: const Icon(Icons.sync),
        iconSize: 20,
        tooltip: compact ? '' : AppL10n.t.refresh,
        style: style,
      ),
    ];
  }

  Widget _localOnlyBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color: scheme.surfaceContainerHighest,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Icon(Icons.info_outline, size: 18, color: scheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              AppL10n.t.todoLocalOnly,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }

  Widget _emptyState() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(AppL10n.t.todoNoLists),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: () => unawaited(_addList()),
            icon: const Icon(Icons.playlist_add),
            label: Text(AppL10n.t.todoNewList),
          ),
        ],
      ),
    );
  }

  void _toggleCollapsed(String listId) {
    setState(() {
      if (!_collapsed.remove(listId)) _collapsed.add(listId);
    });
  }

  Widget _listsTree() {
    return ListView(
      children: [
        for (final list in _snapshot.activeLists) ..._listSection(list),
      ],
    );
  }

  List<Widget> _listSection(TodoList list) {
    final expanded = !_collapsed.contains(list.id);
    final items = _snapshot.activeItems(list.id);
    return [
      _listRow(list, expanded: expanded),
      if (expanded)
        for (final item in items) _itemRow(item),
    ];
  }

  Widget _listRow(TodoList list, {required bool expanded}) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: ValueKey('todo-list-${list.id}'),
      margin: const EdgeInsets.fromLTRB(8, 6, 8, 0),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          IconButton(
            onPressed: () => _toggleCollapsed(list.id),
            icon: Icon(expanded ? Icons.expand_more : Icons.chevron_right),
            iconSize: 20,
            tooltip: '',
          ),
          Expanded(
            child: InkWell(
              onTap: () => _toggleCollapsed(list.id),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Text(
                  list.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
            ),
          ),
          IconButton(
            onPressed: () => unawaited(_addItem(list)),
            icon: const Icon(Icons.add),
            iconSize: 20,
            tooltip: '',
          ),
          PopupMenuButton<String>(
            tooltip: '',
            iconSize: 20,
            padding: EdgeInsets.zero,
            onSelected: (value) {
              if (value == 'rename') unawaited(_renameList(list));
              if (value == 'delete') unawaited(_deleteList(list));
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'rename',
                child: Text(AppL10n.t.todoRenameList),
              ),
              PopupMenuItem(value: 'delete', child: Text(AppL10n.t.delete)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _itemRow(TodoItem item) {
    final subtitle = _subtitle(item);
    return Padding(
      key: ValueKey('todo-item-${item.id}'),
      padding: const EdgeInsets.only(left: 32, right: 8),
      child: Row(
        children: [
          Checkbox(
            value: item.done,
            onChanged: (value) => _toggleItem(item, value ?? false),
          ),
          Expanded(
            child: InkWell(
              onTap: () => unawaited(_editItem(item)),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      item.title,
                      style: item.done
                          ? const TextStyle(
                              decoration: TextDecoration.lineThrough,
                            )
                          : null,
                    ),
                    if (subtitle != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: subtitle,
                      ),
                  ],
                ),
              ),
            ),
          ),
          PopupMenuButton<String>(
            // No tooltip: its grey card reads as a stray block over the list
            // (see 569e34c).
            tooltip: '',
            onSelected: (value) {
              if (value == 'edit') unawaited(_editItem(item));
              if (value == 'delete') {
                unawaited(_deleteItem(item));
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(value: 'edit', child: Text(AppL10n.t.todoEditItem)),
              PopupMenuItem(value: 'delete', child: Text(AppL10n.t.delete)),
            ],
          ),
        ],
      ),
    );
  }

  Widget? _subtitle(TodoItem item) {
    final parts = <String>[
      if (item.note.trim().isNotEmpty) item.note.trim(),
      if (item.due != null) _formatDate(item.due!),
    ];
    if (parts.isEmpty) return null;
    return Text(parts.join(' · '));
  }
}

String _formatDate(DateTime date) {
  final month = date.month.toString().padLeft(2, '0');
  final day = date.day.toString().padLeft(2, '0');
  return '${date.year}-$month-$day';
}

class _ItemDraft {
  const _ItemDraft({
    required this.title,
    required this.note,
    required this.due,
  });

  final String title;
  final String note;
  final DateTime? due;
}

class _ItemDialog extends StatefulWidget {
  const _ItemDialog({this.item});

  final TodoItem? item;

  @override
  State<_ItemDialog> createState() => _ItemDialogState();
}

class _ItemDialogState extends State<_ItemDialog> {
  late final TextEditingController _title = TextEditingController(
    text: widget.item?.title ?? '',
  );
  late final TextEditingController _note = TextEditingController(
    text: widget.item?.note ?? '',
  );
  DateTime? _due;

  @override
  void initState() {
    super.initState();
    _due = widget.item?.due;
  }

  @override
  void dispose() {
    _title.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _pickDue() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _due ?? now,
      firstDate: DateTime(now.year - 5),
      lastDate: DateTime(now.year + 10),
    );
    if (picked == null || !mounted) return;
    setState(() => _due = utcDate(picked));
  }

  void _submit() {
    final title = _title.text.trim();
    if (title.isEmpty) return;
    Navigator.pop(
      context,
      _ItemDraft(title: title, note: _note.text.trim(), due: _due),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        widget.item == null ? AppL10n.t.todoNewItem : AppL10n.t.todoEditItem,
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _title,
              autofocus: true,
              decoration: InputDecoration(labelText: AppL10n.t.todoItemTitle),
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
            ),
            TextField(
              controller: _note,
              decoration: InputDecoration(labelText: AppL10n.t.todoItemNote),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Text(
                    _due == null ? AppL10n.t.todoDueDate : _formatDate(_due!),
                  ),
                ),
                TextButton.icon(
                  onPressed: () => unawaited(_pickDue()),
                  icon: const Icon(Icons.event_outlined),
                  label: Text(AppL10n.t.todoDueDate),
                ),
                if (_due != null)
                  IconButton(
                    onPressed: () => setState(() => _due = null),
                    icon: const Icon(Icons.clear),
                    tooltip: AppL10n.t.todoClearDue,
                  ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(AppL10n.t.cancel),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(widget.item == null ? AppL10n.t.todoAdd : AppL10n.t.save),
        ),
      ],
    );
  }
}

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.title, this.initial = ''});

  final String title;
  final String initial;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initial,
  );

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (name.isEmpty) return;
    Navigator.pop(context, name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _name,
        autofocus: true,
        decoration: InputDecoration(labelText: AppL10n.t.todoListName),
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(AppL10n.t.cancel),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(
            widget.initial.isEmpty ? AppL10n.t.todoAdd : AppL10n.t.save,
          ),
        ),
      ],
    );
  }
}
