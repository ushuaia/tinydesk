import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/features/workspace/session_cycle.dart';

void main() {
  test('sessionIdFromRoute reads plain and server-prefixed routes', () {
    expect(
      sessionIdFromRoute('http://127.0.0.1:49375/session/abc'),
      'abc',
    );
    expect(
      sessionIdFromRoute('http://127.0.0.1:49375/server/zzz/session/abc?x=1'),
      'abc',
    );
    expect(
      sessionIdFromRoute('http://127.0.0.1:49375/server/zzz/session/'),
      isNull,
    );
    expect(sessionIdFromRoute('http://127.0.0.1:49375/'), isNull);
    expect(sessionIdFromRoute(null), isNull);
  });

  test('serverBase keeps the server prefix of the current route', () {
    expect(
      serverBase('http://127.0.0.1:49375/server/zzz/session/abc'),
      'http://127.0.0.1:49375/server/zzz',
    );
    expect(
      serverBase('http://127.0.0.1:49375/session/abc'),
      'http://127.0.0.1:49375',
    );
  });

  test('nextVisitedSession wraps around and skips the current one', () {
    expect(nextVisitedSession(['a', 'b', 'c'], 'a'), 'b');
    expect(nextVisitedSession(['a', 'b', 'c'], 'c'), 'a');
    expect(nextVisitedSession(['a', 'b', 'c'], null), 'a');
    expect(nextVisitedSession(['a'], 'a'), isNull);
    expect(nextVisitedSession(const [], null), isNull);
  });
}
