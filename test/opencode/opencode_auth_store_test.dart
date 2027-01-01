import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/opencode/opencode_auth_store.dart';

void main() {
  setUp(OpencodeAuthStore.clearForTests);

  test('stores, reads and forgets tokens per host', () {
    expect(OpencodeAuthStore.tokenFor('h1'), isNull);
    OpencodeAuthStore.setToken('h1', 'tok');
    expect(OpencodeAuthStore.tokenFor('h1'), 'tok');
    OpencodeAuthStore.setToken('h1', null);
    expect(OpencodeAuthStore.tokenFor('h1'), isNull);
    OpencodeAuthStore.setToken('h2', 'other');
    OpencodeAuthStore.forget('h2');
    expect(OpencodeAuthStore.tokenFor('h2'), isNull);
  });
}
