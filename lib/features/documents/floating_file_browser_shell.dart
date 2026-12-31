import 'package:flutter/material.dart';

/// Full-bleed window for the floating file browser.
///
/// The window subtree stays mounted while minimized ([Visibility] with
/// `maintainSize`), so open documents and unsaved edits survive. It also
/// carries its own [Navigator]: the shell is a sibling of the MaterialApp
/// navigator, so dialogs and menus opened by the page need one.
class FloatingFileBrowserShell extends StatelessWidget {
  const FloatingFileBrowserShell({
    super.key,
    required this.visible,
    required this.expanded,
    required this.child,
  });

  final bool visible;
  final bool expanded;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!visible) return const SizedBox.shrink();
    final media = MediaQuery.of(context);
    final bottomLimit = media.size.height - media.padding.bottom;
    return Stack(
      children: [
        Positioned.fromRect(
          rect: Rect.fromLTWH(
            0,
            media.padding.top,
            media.size.width,
            (bottomLimit - media.padding.top).clamp(0.0, double.infinity),
          ),
          child: Visibility(
            visible: expanded,
            maintainState: true,
            maintainSize: true,
            maintainAnimation: true,
            child: Material(child: _WindowNavigator(child: child)),
          ),
        ),
      ],
    );
  }
}

/// Gives the window its own navigation stack so `showDialog` / `showMenu`
/// called from the page resolve against the window, not the app navigator
/// (which is an ancestor of this overlay).
class _WindowNavigator extends StatelessWidget {
  const _WindowNavigator({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    // Without `none`, the inner navigator would try to share the app's
    // HeroController and assert during the first frame.
    return HeroControllerScope.none(
      child: Navigator(
        pages: [
          MaterialPage<void>(
            key: const ValueKey('floating-file-browser'),
            child: child,
          ),
        ],
        onDidRemovePage: (_) {},
      ),
    );
  }
}
