import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_language.dart';
import '../../session/app_session_manager.dart';
import '../../session/terminal_controller.dart';
import 'floating_ball.dart';

/// Vertical gap between docked window icons.
const double floatingDockGap = 12.0;

const String floatingDockChat = 'chat';
const String floatingDockBrowser = 'browser';
const String floatingDockFiles = 'files';
const String floatingDockTerminal = 'terminal';
const String floatingDockTodo = 'todo';

const List<String> _allDockIds = [
  floatingDockChat,
  floatingDockBrowser,
  floatingDockFiles,
  floatingDockTerminal,
  floatingDockTodo,
];

String _legacyBallPrefix(String id) => switch (id) {
  floatingDockBrowser => 'browser',
  floatingDockFiles => 'filebrowser',
  floatingDockTerminal => 'terminal',
  floatingDockTodo => 'todo',
  _ => '',
};

/// Loads the remembered top-left y for a dock icon. Falls back to the old
/// floating-ball y so existing layouts keep their vertical position.
Future<double?> loadFloatingDockY(String id) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getDouble('floatingDock.$id.y');
    if (saved != null) return saved;
    final legacy = _legacyBallPrefix(id);
    if (legacy.isNotEmpty) return prefs.getDouble('$legacy.ball.y');
  } catch (_) {}
  return null;
}

Future<void> saveFloatingDockY(String id, double y) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('floatingDock.$id.y', y);
  } catch (_) {}
}

/// Starting vertical position when an icon has no saved position yet.
double defaultFloatingDockY(
  String id, {
  required double top,
  required double bottom,
}) {
  if (bottom <= top) return top;
  final factor = switch (id) {
    floatingDockChat => 0.30,
    floatingDockBrowser => 0.58,
    floatingDockFiles => 0.42,
    floatingDockTerminal => 0.62,
    floatingDockTodo => 0.72,
    _ => 0.5,
  };
  return (top + (bottom - top) * factor).clamp(top, bottom).toDouble();
}

/// Resolves vertical positions for the right-side icon column.
///
/// Each icon keeps its desired y when possible. Overlapping icons are packed
/// with at least [iconSize] + [gap] between their tops; when the stack would
/// run past [bottom] it is pulled up while preserving those gaps. [top] and
/// [bottom] are bounds for an icon's top-left y.
Map<String, double> resolveFloatingDockLayout({
  required List<String> ids,
  required Map<String, double> desiredY,
  required double top,
  required double bottom,
  double iconSize = floatingBallSize,
  double gap = floatingDockGap,
}) {
  final result = <String, double>{};
  if (ids.isEmpty) return result;
  final maxTop = math.max(top, bottom);
  final n = ids.length;
  var step = iconSize + gap;
  if (n > 1) {
    final fitStep = (maxTop - top) / (n - 1);
    if (fitStep < step) step = math.max(iconSize, fitStep);
  }

  final order = List<int>.generate(n, (i) => i)
    ..sort((a, b) {
      final ya = (desiredY[ids[a]] ?? top).clamp(top, maxTop).toDouble();
      final yb = (desiredY[ids[b]] ?? top).clamp(top, maxTop).toDouble();
      final compared = ya.compareTo(yb);
      return compared != 0 ? compared : a.compareTo(b);
    });

  final ys = List<double>.filled(n, top);
  var previous = double.negativeInfinity;
  for (var i = 0; i < n; i++) {
    final id = ids[order[i]];
    final wanted = (desiredY[id] ?? top).clamp(top, maxTop).toDouble();
    var y = wanted;
    if (previous.isFinite && y < previous + step) y = previous + step;
    ys[i] = y;
    previous = y;
  }

  if (ys.isNotEmpty && ys.last > maxTop) {
    ys[ys.length - 1] = maxTop;
    for (var i = ys.length - 2; i >= 0; i--) {
      final limit = ys[i + 1] - step;
      if (ys[i] > limit) ys[i] = limit;
    }
    if (ys.first < top) {
      final shift = top - ys.first;
      for (var i = 0; i < ys.length; i++) {
        ys[i] += shift;
      }
    }
  }

  for (var i = 0; i < n; i++) {
    result[ids[order[i]]] = ys[i].clamp(top, maxTop).toDouble();
  }
  return result;
}

/// Shared right-edge icon column for opened-but-minimized windows.
///
/// Clicking an icon restores that window; the currently displayed window
/// collapses back to its own icon. Icons snap to the right edge on release and
/// are packed so no two icons overlap.
class FloatingWindowDock extends StatefulWidget {
  const FloatingWindowDock({super.key, required this.manager});

  final AppSessionManager manager;

  @override
  State<FloatingWindowDock> createState() => _FloatingWindowDockState();
}

class _FloatingWindowDockState extends State<FloatingWindowDock> {
  final Map<String, double> _savedY = {};
  String? _draggingId;
  Offset _dragPos = Offset.zero;

  @override
  void initState() {
    super.initState();
    unawaited(_loadSavedY());
  }

  Future<void> _loadSavedY() async {
    final loaded = <String, double>{};
    for (final id in _allDockIds) {
      final y = await loadFloatingDockY(id);
      if (y != null) loaded[id] = y;
    }
    if (!mounted || loaded.isEmpty) return;
    setState(() => _savedY.addAll(loaded));
  }

  List<_DockItem> _buildItems() {
    final manager = widget.manager;
    final session = manager.activeSession;
    final terminal = manager.terminal;
    final browser = manager.browser;
    final files = manager.fileBrowser;
    final todo = manager.todo;
    final anyExpanded =
        (terminal.visible && terminal.expanded) ||
        (browser != null && browser.visible && browser.expanded) ||
        (files != null && files.visible && files.expanded) ||
        (todo != null && todo.visible && todo.expanded);

    final items = <_DockItem>[];
    if (session != null && anyExpanded) {
      items.add(
        _DockItem(
          id: floatingDockChat,
          label: AppL10n.t.chatSession,
          icon: Icons.auto_awesome,
          onTap: manager.showWorkspace,
        ),
      );
    }
    if (browser != null && browser.visible && !browser.expanded) {
      items.add(
        _DockItem(
          id: floatingDockBrowser,
          label: AppL10n.t.browserTitle,
          icon: Icons.public,
          onTap: manager.showBrowser,
          onLongPress: browser.close,
        ),
      );
    }
    if (files != null && files.visible && !files.expanded) {
      items.add(
        _DockItem(
          id: floatingDockFiles,
          label: AppL10n.t.filesTitle,
          icon: Icons.folder_open,
          onTap: manager.showFileBrowser,
          onLongPress: () => unawaited(files.requestClose()),
        ),
      );
    }
    if (terminal.visible && !terminal.expanded) {
      items.add(
        _DockItem(
          id: floatingDockTerminal,
          label: AppL10n.t.terminal,
          icon: Icons.terminal,
          statusColor: _terminalStatusColor(terminal.status),
          onTap: () => unawaited(manager.showTerminal()),
          onLongPress: () => unawaited(terminal.close()),
        ),
      );
    }
    if (todo != null && todo.visible && !todo.expanded) {
      items.add(
        _DockItem(
          id: floatingDockTodo,
          label: AppL10n.t.todoTitle,
          icon: Icons.checklist,
          onTap: manager.showTodo,
          onLongPress: todo.close,
        ),
      );
    }
    return items;
  }

  Offset _clampDrag(
    Offset value,
    Size screen,
    EdgeInsets padding,
    double bottomLimit,
  ) {
    final maxX = math.max(0.0, screen.width - floatingBallSize);
    final minY = padding.top;
    final maxY = math.max(minY, bottomLimit - floatingBallSize);
    return Offset(
      value.dx.clamp(0.0, maxX).toDouble(),
      value.dy.clamp(minY, maxY).toDouble(),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.manager,
      builder: (context, _) {
        final media = MediaQuery.of(context);
        final screen = media.size;
        final macTop = defaultTargetPlatform == TargetPlatform.macOS
            ? 28.0
            : 0.0;
        final bottomLimit =
            screen.height -
            math.max(media.viewInsets.bottom, media.padding.bottom);
        final trackTop = media.padding.top + macTop + floatingBallEdge;
        final trackBottom = math.max(
          trackTop,
          bottomLimit - floatingBallSize - floatingBallEdge,
        );
        final dockLeft =
            screen.width -
            media.padding.right -
            floatingBallSize -
            floatingBallEdge;
        final items = _buildItems();
        if (items.isEmpty) return const SizedBox.shrink();
        final ids = [for (final item in items) item.id];
        final desired = <String, double>{
          for (final item in items)
            item.id:
                _savedY[item.id] ??
                defaultFloatingDockY(
                  item.id,
                  top: trackTop,
                  bottom: trackBottom,
                ),
        };
        final layout = resolveFloatingDockLayout(
          ids: ids,
          desiredY: desired,
          top: trackTop,
          bottom: trackBottom,
        );
        return Stack(
          children: [
            for (final item in items)
              _buildIcon(
                item: item,
                layoutLeft: dockLeft,
                layoutTop: layout[item.id] ?? trackTop,
                screen: screen,
                media: media.padding,
                bottomLimit: bottomLimit,
                trackTop: trackTop,
                trackBottom: trackBottom,
              ),
          ],
        );
      },
    );
  }

  Widget _buildIcon({
    required _DockItem item,
    required double layoutLeft,
    required double layoutTop,
    required Size screen,
    required EdgeInsets media,
    required double bottomLimit,
    required double trackTop,
    required double trackBottom,
  }) {
    final dragging = _draggingId == item.id;
    return AnimatedPositioned(
      key: ValueKey('floating-dock-${item.id}-slot'),
      duration: dragging ? Duration.zero : const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      left: dragging ? _dragPos.dx : layoutLeft,
      top: dragging ? _dragPos.dy : layoutTop,
      child: GestureDetector(
        key: ValueKey('floating-dock-${item.id}'),
        behavior: HitTestBehavior.opaque,
        onTap: item.onTap,
        onLongPress: item.onLongPress,
        onPanStart: (_) {
          setState(() {
            _draggingId = item.id;
            _dragPos = Offset(layoutLeft, layoutTop);
          });
        },
        onPanUpdate: (details) {
          setState(() {
            _dragPos = _clampDrag(
              _dragPos + details.delta,
              screen,
              media,
              bottomLimit,
            );
          });
        },
        onPanEnd: (_) {
          final draggedId = _draggingId;
          if (draggedId == null) return;
          final dropY = _dragPos.dy;
          final current = _buildItems();
          final ids = [for (final entry in current) entry.id];
          if (!ids.contains(draggedId)) {
            setState(() => _draggingId = null);
            return;
          }
          final desired = <String, double>{
            for (final id in ids)
              id: id == draggedId
                  ? dropY
                  : (_savedY[id] ??
                        defaultFloatingDockY(
                          id,
                          top: trackTop,
                          bottom: trackBottom,
                        )),
          };
          final resolved = resolveFloatingDockLayout(
            ids: ids,
            desiredY: desired,
            top: trackTop,
            bottom: trackBottom,
          );
          setState(() {
            _savedY.addAll(resolved);
            _draggingId = null;
          });
          for (final entry in resolved.entries) {
            unawaited(saveFloatingDockY(entry.key, entry.value));
          }
        },
        child: _DockIcon(item: item),
      ),
    );
  }
}

class _DockItem {
  const _DockItem({
    required this.id,
    required this.label,
    required this.icon,
    required this.onTap,
    this.onLongPress,
    this.statusColor,
  });

  final String id;
  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Color? statusColor;
}

class _DockIcon extends StatelessWidget {
  const _DockIcon({required this.item});

  final _DockItem item;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: item.label,
      button: true,
      child: Material(
        elevation: 10,
        color: const Color(0xFF1B1B1B),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: floatingBallSize,
          height: floatingBallSize,
          child: Stack(
            children: [
              Center(child: Icon(item.icon, color: Colors.white, size: 26)),
              if (item.statusColor != null)
                Positioned(
                  right: 10,
                  top: 10,
                  child: Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                      color: item.statusColor,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: const Color(0xFF1B1B1B),
                        width: 1.5,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

Color _terminalStatusColor(TerminalStatus status) {
  return switch (status) {
    TerminalStatus.open => const Color(0xFF4CD964),
    TerminalStatus.opening => const Color(0xFFFFB020),
    _ => const Color(0xFFFF453A),
  };
}
