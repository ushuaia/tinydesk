import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/ssh/async_cache.dart';

void main() {
  test('concurrent callers share one creation', () async {
    var creates = 0;
    final gate = Completer<void>();
    final cache = AsyncCache<int>(() async {
      creates++;
      await gate.future;
      return 42;
    });

    final results = [cache.value, cache.value, cache.value];
    gate.complete();

    expect(await Future.wait(results), [42, 42, 42]);
    expect(creates, 1);

    // Later calls reuse the finished value.
    expect(await cache.value, 42);
    expect(creates, 1);
  });

  test('a failed creation is retried by the next call', () async {
    var attempts = 0;
    final cache = AsyncCache<int>(() async {
      attempts++;
      if (attempts == 1) throw StateError('boom');
      return 7;
    });

    await expectLater(cache.value, throwsStateError);
    expect(await cache.value, 7);
    expect(attempts, 2);
  });

  test('clear forces a fresh creation', () async {
    var creates = 0;
    final cache = AsyncCache<int>(() async => ++creates);

    expect(await cache.value, 1);
    cache.clear();
    expect(await cache.value, 2);
    expect(creates, 2);
  });
}
