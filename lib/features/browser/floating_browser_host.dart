import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_language.dart';
import '../../core/ball_snap.dart';
import '../../data/site_store.dart';
import '../../session/app_session_manager.dart';
import '../../session/browser_controller.dart';
import '../../session/host_session.dart';
import '../workspace/floating_window_navigator.dart';
import 'site_browser_page.dart';

const _ballSize = 56.0;
const _edge = 12.0;
const _ballXKey = 'browser.ball.x';
const _ballYKey = 'browser.ball.y';

/// Root-level host for the floating intranet browser.
///
/// Mirrors the To-dos host: every session with the window open keeps a live
/// [SiteBrowserPage] in an [IndexedStack], so minimizing or switching hosts
/// never tears down a tunnel forward or the browsing state.
class FloatingBrowserHost extends StatefulWidget {
  const FloatingBrowserHost({super.key, required this.manager});

  final AppSessionManager manager;

  @override
  State<FloatingBrowserHost> createState() => _FloatingBrowserHostState();
}

class _FloatingBrowserHostState extends State<FloatingBrowserHost>
    with WidgetsBindingObserver {
  Offset? _ballOffset;
  final Map<String, GlobalKey> _pageKeys = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadBallOffset());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Future<bool> didPopRoute() async {
    final controller = widget.manager.browser;
    if (controller == null || !controller.expanded) return false;
    controller.minimize();
    return true;
  }

  Future<void> _loadBallOffset() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      final x = prefs.getDouble(_ballXKey);
      final y = prefs.getDouble(_ballYKey);
      if (x != null && y != null) {
        setState(() => _ballOffset = Offset(x, y));
      }
    } catch (_) {}
  }

  void _snapAndSaveBall(Size screen, EdgeInsets safe) {
    final current = _ballOffset ?? _defaultOffset(screen, safe);
    setState(() {
      _ballOffset = snapBallToEdge(current, screen, safe, _ballSize);
    });
    unawaited(_saveBallOffset());
  }

  Future<void> _saveBallOffset() async {
    final offset = _ballOffset;
    if (offset == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_ballXKey, offset.dx);
      await prefs.setDouble(_ballYKey, offset.dy);
    } catch (_) {}
  }

  Offset _defaultOffset(Size screen, EdgeInsets safe) {
    return Offset(
      screen.width - _ballSize - _edge,
      (screen.height - safe.bottom) * 0.58,
    );
  }

  void _dragBall(Offset delta, Size screen, EdgeInsets safe) {
    final current = _ballOffset ?? _defaultOffset(screen, safe);
    final next = current + delta;
    final minY = safe.top + _edge;
    final maxY = math.max(
      minY,
      screen.height - safe.bottom - _ballSize - _edge,
    );
    setState(() {
      _ballOffset = Offset(
        next.dx
            .clamp(_edge, math.max(_edge, screen.width - _ballSize - _edge))
            .toDouble(),
        next.dy.clamp(minY, maxY).toDouble(),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.manager,
      builder: (context, _) {
        final media = MediaQuery.of(context);
        final controller = widget.manager.browser;
        if (controller == null || !controller.visible) {
          return const SizedBox.shrink();
        }
        final opened = [
          for (final session in widget.manager.sessions)
            if (session.browser.visible) session,
        ];
        // The window stays mounted while minimized (invisible), so an open
        // site and its forward survive the Cmd+~ round trip.
        if (opened.isEmpty) {
          return Stack(
            children: [_buildBall(controller, media.size, media.padding)],
          );
        }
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
            if (!controller.expanded)
              _buildBall(controller, media.size, media.padding),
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
      pageKey: ValueKey('floating-browser-${session.host.id}'),
      child: SiteBrowserPage(
        key: key,
        hostName: session.host.name,
        store: SiteStore(hostId: session.host.id),
        tunnel: () => session.connection.session,
        connection: session.connection,
        onReconnect: () => widget.manager.retry(session.host.id),
        isLocal: session.host.isLocal,
      ),
    );
  }

  Widget _buildBall(
    BrowserController controller,
    Size screen,
    EdgeInsets safe,
  ) {
    final fallback = _defaultOffset(screen, safe);
    final saved = _ballOffset ?? fallback;
    final minY = safe.top + _edge;
    final maxY = math.max(
      minY,
      screen.height - safe.bottom - _ballSize - _edge,
    );
    final offset = Offset(
      saved.dx
          .clamp(_edge, math.max(_edge, screen.width - _ballSize - _edge))
          .toDouble(),
      saved.dy.clamp(minY, maxY).toDouble(),
    );
    return Positioned(
      left: offset.dx,
      top: offset.dy,
      child: GestureDetector(
        onTap: widget.manager.showBrowser,
        onLongPress: controller.close,
        onPanUpdate: (details) => _dragBall(details.delta, screen, safe),
        onPanEnd: (_) => _snapAndSaveBall(screen, safe),
        child: const _BrowserBall(),
      ),
    );
  }
}

class _BrowserBall extends StatelessWidget {
  const _BrowserBall();

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: AppL10n.t.browserTitle,
      button: true,
      child: Material(
        elevation: 10,
        color: const Color(0xFF1B1B1B),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: const SizedBox(
          width: _ballSize,
          height: _ballSize,
          child: Center(
            child: Icon(Icons.public, color: Colors.white, size: 26),
          ),
        ),
      ),
    );
  }
}
