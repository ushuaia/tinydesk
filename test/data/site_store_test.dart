import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/data/site_store.dart';

import '../support/fake_remote_fs.dart';

const _root = '/home/test/.tinydesk/browser';

class _UnreadableFs extends FakeRemoteFs {
  @override
  Future<String> readText(String path) async => throw StateError('sftp busy');
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  SiteEntry site({
    String id = 's1',
    String name = 'Grafana',
    String scheme = 'http',
    String host = '192.168.1.10',
    int port = 3000,
    String path = '',
    int? localPort,
  }) {
    return SiteEntry(
      id: id,
      name: name,
      scheme: scheme,
      targetHost: host,
      targetPort: port,
      path: path,
      localPort: localPort,
    );
  }

  test('a new site gets a free local port', () async {
    final store = SiteStore(hostId: 'h1');

    final first = await store.upsert(site());
    expect(first.localPort, 49390);

    final second = await store.upsert(
      site(id: 's2', name: 'Jupyter', port: 8888),
    );
    expect(second.localPort, 49391);
  });

  test('an edited site keeps its local port', () async {
    final store = SiteStore(hostId: 'h1');
    final created = await store.upsert(site());

    final edited = created.copyWith(name: '监控面板', targetPort: 3001);
    final saved = await store.upsert(edited);

    expect(saved.localPort, created.localPort);
    expect(saved.name, '监控面板');
    final all = await store.load();
    expect(all, hasLength(1));
  });

  test('the cache survives a restart', () async {
    final store = SiteStore(hostId: 'h1');
    await store.upsert(site());
    await store.upsert(site(id: 's2', name: 'Jupyter', port: 8888));

    final restored = await SiteStore(hostId: 'h1').load();
    expect(restored, hasLength(2));
    expect(restored.first.name, 'Grafana');
    expect(restored.first.localPort, isNotNull);
  });

  test('remove drops the entry and frees nothing else', () async {
    final store = SiteStore(hostId: 'h1');
    final first = await store.upsert(site());
    await store.upsert(site(id: 's2', name: 'Jupyter', port: 8888));

    await store.remove(first.id);

    final all = await SiteStore(hostId: 'h1').load();
    expect(all.map((s) => s.id), ['s2']);
  });

  test('a path override keeps its query out of the encoded path', () {
    final entry = site(path: '/vnc.html', localPort: 49391);

    final local = entry.localUri(
      pathOverride: '/vnc.html?autoconnect=1&resize=scale',
    );

    expect(
      local.toString(),
      'http://127.0.0.1:49391/vnc.html?autoconnect=1&resize=scale',
    );
    expect(local.path, '/vnc.html');
    expect(local.query, 'autoconnect=1&resize=scale');
  });

  test('the target URL keeps its query too', () {
    final entry = site(path: '/vnc.html', localPort: 49391);

    final target = entry.targetUri(
      pathOverride: '/vnc.html?autoconnect=1&resize=scale',
    );

    expect(
      target.toString(),
      'http://192.168.1.10:3000/vnc.html?autoconnect=1&resize=scale',
    );
    expect(target.path, '/vnc.html');
    expect(target.query, 'autoconnect=1&resize=scale');
  });

  test('a bare path override still gets a leading slash', () {
    final entry = site(localPort: 49391);

    final local = entry.localUri(pathOverride: 'd/1?tab=todos');

    expect(local.path, '/d/1');
    expect(local.query, 'tab=todos');
  });

  test('a read failure never overwrites sites the host already has', () async {
    final store = SiteStore(hostId: 'h1');
    await store.upsert(site(id: 'a', name: 'Local'));
    final fs = _UnreadableFs();
    fs.put(
      '$_root/sites.json',
      '{"version":1,"sites":[{"id":"r1","name":"Remote","scheme":"http",'
      '"targetHost":"10.0.0.9","targetPort":8080,"path":"","localPort":null,'
      '"updatedAt":"2026-12-10T11:00:00Z","deleted":false}]}',
    );

    final visible = await store.syncRemote(fs);

    expect(visible.map((s) => s.id), ['a']);
    expect(fs.files['$_root/sites.json'], contains('"id":"r1"'));
  });

  test('an unrecognised sites schema is left untouched', () async {
    final store = SiteStore(hostId: 'h1');
    await store.upsert(site(id: 'a', name: 'Local'));
    final fs = FakeRemoteFs();
    fs.put('$_root/sites.json', '{"version":9,"sites":"future"}');

    final visible = await store.syncRemote(fs);

    expect(visible.map((s) => s.id), ['a']);
    expect(fs.files['$_root/sites.json'], '{"version":9,"sites":"future"}');
  });
}
