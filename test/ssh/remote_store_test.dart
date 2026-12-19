import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/ssh/remote_store.dart';

import '../support/fake_remote_fs.dart';

class _ErrorFs extends FakeRemoteFs {
  @override
  Future<String> readText(String path) async => throw StateError('sftp busy');
}

void main() {
  test('ensureRemoteDir creates each missing segment', () async {
    final fs = FakeRemoteFs();

    final dir = await ensureRemoteDir(fs, '.tinydesk/browser');

    expect(dir, '/home/test/.tinydesk/browser');
    expect(
      fs.dirs,
      containsAll(['/home/test/.tinydesk', '/home/test/.tinydesk/browser']),
    );
  });

  test('readRemoteText returns null for a missing file', () async {
    final fs = FakeRemoteFs();
    expect(await readRemoteText(fs, '/missing'), isNull);
  });

  test('readRemoteText rethrows transport failures', () async {
    await expectLater(
      readRemoteText(_ErrorFs(), '/x'),
      throwsA(isA<StateError>()),
    );
  });

  test('readRemoteText returns the content when present', () async {
    final fs = FakeRemoteFs()..put('/x', 'hello');
    expect(await readRemoteText(fs, '/x'), 'hello');
  });
}
