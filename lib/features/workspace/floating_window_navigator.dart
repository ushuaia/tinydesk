import 'package:flutter/material.dart';

/// Gives a floating window its own navigation stack.
///
/// The floating windows are siblings of (and painted above) the app's
/// navigator. Dialogs, popup menus and tooltips opened by their pages would
/// otherwise be pushed on the app navigator and hidden underneath the window.
/// Wrapping the page in a nested navigator keeps those routes inside the
/// window, above its content.
class FloatingWindowNavigator extends StatelessWidget {
  const FloatingWindowNavigator({
    super.key,
    required this.pageKey,
    required this.child,
  });

  final LocalKey pageKey;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    // Without `none`, the inner navigator would try to share the app's
    // HeroController and assert during the first frame.
    return HeroControllerScope.none(
      child: Navigator(
        pages: [MaterialPage<void>(key: pageKey, child: child)],
        onDidRemovePage: (_) {},
      ),
    );
  }
}
