import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/ssh/tunnel_session.dart';

import '../support/fake_tunnel_session.dart';

void main() {
  test('delegates to the current session after it is swapped', () async {
    final a = FakeTunnelSession(home: '/home/a');
    final b = FakeTunnelSession(home: '/home/b');
    final session = SwappableTunnelSession(a);

    expect(session.current, same(a));
    expect(await session.homeDirectory(), '/home/a');

    session.current = b;

    expect(session.current, same(b));
    expect(await session.homeDirectory(), '/home/b');
    expect(await session.listDirectory('/'), isEmpty);
  });

  test('closed follows the swapped-in session', () async {
    final a = FakeTunnelSession();
    final b = FakeTunnelSession();
    final session = SwappableTunnelSession(a);
    session.current = b;

    await b.close();
    await session.closed;
  });
}
