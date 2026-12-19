import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/data/browser_session.dart';
import 'package:tinydesk/data/browser_sync.dart';
import 'package:tinydesk/data/site_store.dart';

import '../support/fake_remote_fs.dart';

const _root = '/home/test/.tinydesk/browser';

class _UnreadableFs extends FakeRemoteFs {
  @override
  Future<String> readText(String path) async => throw StateError('sftp busy');
}

SiteEntry _site(
  String id, {
  String name = 'site',
  String updatedAt = '2026-12-10T10:00:00Z',
  bool deleted = false,
}) {
  return SiteEntry(
    id: id,
    name: name,
    targetHost: '192.168.1.10',
    targetPort: 3000,
    updatedAt: DateTime.parse(updatedAt),
    deleted: deleted,
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('site merge keeps the newer edit and tombstones', () {
    final local = _site('a', name: 'local', updatedAt: '2026-12-10T10:00:00Z');
    final remote = _site('a', name: 'remote', updatedAt: '2026-12-10T11:00:00Z');
    expect(mergeSites([local], [remote]).single.name, 'remote');

    final deleted = _site(
      'a',
      deleted: true,
      updatedAt: '2026-12-10T12:00:00Z',
    );
    expect(mergeSites([remote], [deleted]).single.deleted, isTrue);
  });

  test('a local site is pushed to the host', () async {
    final store = SiteStore(hostId: 'h1');
    final saved = await store.upsert(_site('a', name: 'Grafana'));
    final fs = FakeRemoteFs();

    final merged = await store.syncRemote(fs);

    expect(merged.single.name, 'Grafana');
    final raw = fs.files['$_root/sites.json'];
    expect(raw, isNotNull);
    expect(raw, contains(saved.id));
  });

  test('a remote site is pulled into the local list', () async {
    final store = SiteStore(hostId: 'h1');
    final fs = FakeRemoteFs();
    fs.put(
      '$_root/sites.json',
      '{"version":1,"sites":[{"id":"r1","name":"Remote","scheme":"http",'
      '"targetHost":"10.0.0.9","targetPort":8080,"path":"","localPort":null,'
      '"updatedAt":"2026-12-10T11:00:00Z","deleted":false}]}',
    );

    final merged = await store.syncRemote(fs);

    expect(merged.map((s) => s.id), contains('r1'));
    expect((await store.load()).map((s) => s.name), contains('Remote'));
  });

  test('a remote tombstone hides the local site', () async {
    final store = SiteStore(hostId: 'h1');
    final saved = await store.upsert(_site('a', name: 'Grafana'));
    final fs = FakeRemoteFs();
    fs.put(
      '$_root/sites.json',
      '{"version":1,"sites":[{"id":"${saved.id}","name":"Grafana",'
      '"scheme":"http","targetHost":"192.168.1.10","targetPort":3000,'
      '"path":"","localPort":null,'
      '"updatedAt":"2030-01-01T00:00:00Z","deleted":true}]}',
    );

    final merged = await store.syncRemote(fs);

    expect(merged, isEmpty);
    expect(await store.load(), isEmpty);
  });

  test('the open-tab session follows the newest device', () async {
    final fs = FakeRemoteFs();
    fs.put(
      '$_root/session.json',
      '{"tabs":[{"siteId":"a","path":"/x"},{"siteId":"b","path":""}],'
      '"active":1,"updatedAt":"2026-12-10T11:00:00Z"}',
    );
    final sync = BrowserSync(hostId: 'h1');

    final result = await sync.sync(
      fs,
      const BrowserSessionState(
        updatedAt: null,
      ),
    );

    expect(result.sessionChanged, isTrue);
    expect(result.session.tabs, hasLength(2));
    expect(result.session.active, 1);
    expect(
      (await BrowserSessionStore(hostId: 'h1').load()).tabs,
      hasLength(2),
    );
  });

  test('a newer local session is pushed to the host', () async {
    final fs = FakeRemoteFs();
    final local = BrowserSessionState(
      tabs: const [BrowserTabState(siteId: 'a')],
      active: 0,
      updatedAt: DateTime.parse('2026-12-10T12:00:00Z'),
    );

    final result = await BrowserSync(hostId: 'h1').sync(fs, local);

    expect(result.sessionChanged, isFalse);
    expect(fs.files['$_root/session.json'], contains('"siteId":"a"'));
  });

  test('a session read failure does not overwrite the host session', () async {
    final fs = _UnreadableFs();
    fs.put(
      '$_root/session.json',
      '{"tabs":[{"siteId":"r1","path":""}],"active":0,'
      '"updatedAt":"2030-01-01T00:00:00Z"}',
    );
    final local = BrowserSessionState(
      tabs: const [BrowserTabState(siteId: 'a')],
      active: 0,
      updatedAt: DateTime.parse('2026-12-10T12:00:00Z'),
    );

    final result = await BrowserSync(hostId: 'h1').sync(fs, local);

    expect(result.sessionChanged, isFalse);
    expect(result.session.tabs.single.siteId, 'a');
    expect(fs.files['$_root/session.json'], contains('"siteId":"r1"'));
  });
}
