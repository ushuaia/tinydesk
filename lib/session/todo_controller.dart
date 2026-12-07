import 'package:flutter/foundation.dart';

/// Per-session state of the floating To-dos window.
///
/// Only the window chrome lives here. The lists, the local cache and the sync
/// timers stay inside `TodoPage`, which the floating host keeps alive in an
/// `IndexedStack` so minimizing never stops a sync.
class TodoController extends ChangeNotifier {
  bool _visible = false;
  bool _expanded = false;

  bool get visible => _visible;

  bool get expanded => _expanded;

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
