import 'package:flutter/foundation.dart';

/// Per-session state of the floating browser window.
///
/// Only the window chrome lives here. The sites, forwards and WebView state
/// stay inside `SiteBrowserPage`, kept alive by the host's IndexedStack.
class BrowserController extends ChangeNotifier {
  bool _visible = false;
  bool _expanded = false;

  /// Set by the browser page so a system back can dismiss in-page transient
  /// state (the compact address editor) before the window minimizes. Returns
  /// true when it consumed the gesture.
  bool Function()? _backHandler;

  bool get visible => _visible;

  bool get expanded => _expanded;

  void attachBackHandler(bool Function()? handler) {
    _backHandler = handler;
  }

  /// Handles a system back gesture: the page gets the first chance, then an
  /// expanded window minimizes. Returns whether the gesture was handled.
  bool handleBack() {
    if (!_expanded) return false;
    final handler = _backHandler;
    if (handler != null && handler()) return true;
    minimize();
    return true;
  }

  void show() {
    final changed = !_visible || !_expanded;
    _visible = true;
    _expanded = true;
    if (changed) notifyListeners();
  }

  void minimize() {
    if (!_expanded) return;
    _expanded = false;
    notifyListeners();
  }

  void close() {
    if (!_visible && !_expanded) return;
    _visible = false;
    _expanded = false;
    notifyListeners();
  }
}
