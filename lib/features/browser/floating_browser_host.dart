import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../data/site_store.dart';
import '../../session/app_session_manager.dart';
import '../../session/host_session.dart';
import '../workspace/floating_window_navigator.dart';
import 'site_browser_page.dart';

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
    final controller = widget.manager.browser;
    if (controller == null) return false;
    return controller.handleBack();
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
        if (opened.isEmpty) return const SizedBox.shrink();
        // The window stays mounted while minimized (invisible), so an open
        // site and its forward survive the Cmd+~ round trip.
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
      pageKey: ValueKey('floating-browser-${session.host.id}'),
      child: SiteBrowserPage(
        key: key,
        hostName: session.host.name,
        store: SiteStore(hostId: session.host.id),
        tunnel: () => session.connection.session,
        connection: session.connection,
        onReconnect: () => widget.manager.retry(session.host.id),
        isLocal: session.host.isLocal,
        browserController: session.browser,
      ),
    );
  }
}
