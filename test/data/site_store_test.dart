import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/data/site_store.dart';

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
}
