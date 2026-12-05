import 'dart:async';

/// Lazily creates one async resource and shares the same future with every
/// concurrent caller.
///
/// The usual `_value ??= await create()` is not atomic: several callers that
/// arrive before the first `await` completes each run `create()` and only the
/// last result is kept, leaking the others. For SSH that means several SFTP
/// subsystems at once, which can exhaust the server's per-connection
/// `MaxSessions` limit.
class AsyncCache<T> {
  AsyncCache(this._create);

  final Future<T> Function() _create;
  Future<T>? _future;

  /// The shared resource. A failed creation is forgotten so the next call can
  /// retry.
  Future<T> get value {
    final existing = _future;
    if (existing != null) return existing;
    final created = _create();
    _future = created;
    created.then<void>(
      (_) {},
      onError: (Object _) {
        if (identical(_future, created)) _future = null;
      },
    );
    return created;
  }

  /// The in-flight creation, if any. Callers that close the resource use this
  /// to wait for a still-opening instance.
  Future<T>? get pending => _future;

  void clear() {
    _future = null;
  }
}
