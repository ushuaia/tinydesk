import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../data/todo_store.dart';
import '../../session/app_session_manager.dart';
import '../../session/host_session.dart';
import '../workspace/floating_window_navigator.dart';
import 'todo_page.dart';

/// Root-level host for the floating To-dos window.
///
/// Mirrors the file browser: every session that has the window open keeps a
/// live [TodoPage] in an [IndexedStack], so minimizing to the dock or
/// switching hosts never stops a sync or discards the scroll position.
class FloatingTodoHost extends StatefulWidget {
  const FloatingTodoHost({super.key, required this.manager});

  final AppSessionManager manager;

  @override
  State<FloatingTodoHost> createState() => _FloatingTodoHostState();
}

class _FloatingTodoHostState extends State<FloatingTodoHost>
    with WidgetsBindingObserver {
  final Map<String, GlobalKey> _pageKeys = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Future<bool> didPopRoute() async {
    final controller = widget.manager.todo;
    if (controller == null || !controller.expanded) return false;
    controller.minimize();
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.manager,
      builder: (context, _) {
        final media = MediaQuery.of(context);
        final controller = widget.manager.todo;
        if (controller == null || !controller.visible) {
          return const SizedBox.shrink();
        }
        final opened = [
          for (final session in widget.manager.sessions)
            if (session.todo.visible) session,
        ];
        if (opened.isEmpty) return const SizedBox.shrink();
        // The window stays mounted while minimized (invisible), so the open
        // lists survive the Cmd+~ round trip.
        return Stack(
          children: [
            Positioned.fromRect(
              rect: Rect.fromLTWH(
                0,
                media.padding.top,
                media.size.width,
                (media.size.height - media.padding.top - media.padding.bottom)
                    .clamp(0.0, double.infinity),
              ),
              child: Visibility(
                visible: controller.expanded,
                maintainState: true,
                maintainSize: true,
                maintainAnimation: true,
                child: _buildWindows(opened),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildWindows(List<HostSession> opened) {
    final activeId = widget.manager.activeSession?.host.id;
    final index = math.max(0, opened.indexWhere((s) => s.host.id == activeId));
    return IndexedStack(
      index: index,
      children: [for (final session in opened) _buildWindow(session)],
    );
  }

  Widget _buildWindow(HostSession session) {
    final key = _pageKeys.putIfAbsent(session.host.id, GlobalKey.new);
    return FloatingWindowNavigator(
      pageKey: ValueKey('floating-todo-${session.host.id}'),
      child: TodoPage(
        key: key,
        hostName: session.host.name,
        store: TodoStore(hostId: session.host.id),
        tunnel: () => session.connection.session,
        localOnly: session.host.isLocal,
        floating: true,
      ),
    );
  }
}
