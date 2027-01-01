import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/agent/agent_backend.dart';
import 'package:tinydesk/agent/agent_backend_runtime.dart';
import 'package:tinydesk/agent/agent_state_store.dart';
import 'package:tinydesk/agent/dsh_runtime.dart';
import 'package:tinydesk/core/connection_controller.dart';
import 'package:tinydesk/core/connection_state.dart';
import 'package:tinydesk/data/host.dart';
import 'package:tinydesk/opencode/opencode_errors.dart';
import 'package:tinydesk/ssh/tunnel_session.dart';

import '../support/fake_tunnel_session.dart';

class _TrackingSession extends FakeTunnelSession {
  bool closedByController = false;

  @override
  Future<void> close() async {
    closedByController = true;
    await super.close();
  }
}

class _FakeBackend implements AgentBackendRuntime {
  _FakeBackend(this.id);

  @override
  final AgentBackendId id;

  Object? error;
  int calls = 0;
  Host? lastHost;
  void Function()? onEnsure;

  @override
  int localPortFor(Host host) =>
      id == AgentBackendId.opencode ? host.localPort : host.dshLocalPort;

  @override
  String originFor(Host host) => 'http://127.0.0.1:${localPortFor(host)}';

  @override
  Future<AgentEndpoint> ensure({
    required TunnelSession session,
    required Host host,
    required bool autoStart,
    required void Function(ConnectionPhase phase) onPhase,
  }) async {
    calls++;
    lastHost = host;
    onPhase(ConnectionPhase.probing);
    onEnsure?.call();
    final failure = error;
    if (failure != null) throw failure;
    return AgentEndpoint(
      backend: id,
      origin: originFor(host),
      localPort: localPortFor(host),
      remotePort: id == AgentBackendId.dsh ? 3080 : 49374,
      tokenUrl: id == AgentBackendId.dsh
          ? 'http://127.0.0.1:${host.dshLocalPort}/?token=t0k'
          : null,
    );
  }
}

Host _host({AgentPreference preference = AgentPreference.auto}) => Host(
  id: 'h1',
  name: 'dev',
  host: '10.0.0.2',
  port: 22,
  username: 'me',
  remotePort: 49374,
  localPort: 49375,
  autoStartServer: true,
  agentPreference: preference,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeBackend opencode;
  late _FakeBackend dsh;
  late _TrackingSession session;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    opencode = _FakeBackend(AgentBackendId.opencode);
    dsh = _FakeBackend(AgentBackendId.dsh);
    session = _TrackingSession();
  });

  ConnectionController controller() => ConnectionController(
    retryCooldown: Duration.zero,
    backends: AgentBackends(opencode: opencode, dsh: dsh),
    opener: (host, key, pass, onUnknown, onChanged) async => session,
  );

  test('auto falls back from opencode to dsh when opencode fails', () async {
    opencode.error = const ServerUnreachable('opencode missing');
    final c = controller();
    addTearDown(c.dispose);

    await c.connect(_host(), 'KEY');

    expect(c.state.phase, ConnectionPhase.ready);
    expect(c.activeBackend, AgentBackendId.dsh);
    expect(c.activeEndpoint?.localPort, 50375);
    expect(c.activeEndpoint?.tokenUrl, contains('token=t0k'));
    expect(opencode.calls, 1);
    expect(dsh.calls, 1);
    expect(await const AgentStateStore().lastBackend('h1'), AgentBackendId.dsh);
  });

  test('auto prefers opencode by default', () async {
    final c = controller();
    addTearDown(c.dispose);

    await c.connect(_host(), 'KEY');

    expect(c.activeBackend, AgentBackendId.opencode);
    expect(opencode.calls, 1);
    expect(dsh.calls, 0);
  });

  test('auto prefers the last successful backend', () async {
    SharedPreferences.setMockInitialValues({'agent.last.v1.h1': 'dsh'});
    final c = controller();
    addTearDown(c.dispose);

    await c.connect(_host(), 'KEY');

    expect(c.activeBackend, AgentBackendId.dsh);
    expect(dsh.calls, 1);
    expect(opencode.calls, 0);
  });

  test('auto falls back to the other backend when last fails', () async {
    SharedPreferences.setMockInitialValues({'agent.last.v1.h1': 'dsh'});
    dsh.error = const DshNotInstalledException();
    final c = controller();
    addTearDown(c.dispose);

    await c.connect(_host(), 'KEY');

    expect(c.state.phase, ConnectionPhase.ready);
    expect(c.activeBackend, AgentBackendId.opencode);
    expect(dsh.calls, 1);
    expect(opencode.calls, 1);
  });

  test('explicit dsh does not silently fall back to opencode', () async {
    dsh.error = const DshNotInstalledException();
    final c = controller();
    addTearDown(c.dispose);

    await c.connect(_host(preference: AgentPreference.dsh), 'KEY');

    expect(c.state.phase, ConnectionPhase.failed);
    expect(c.state.message, contains('DeepSeek Harness'));
    expect(dsh.calls, 1);
    expect(opencode.calls, 0);
    expect(c.activeBackend, isNull);
  });

  test('switchAgent swaps backend without closing the tunnel', () async {
    final c = controller();
    addTearDown(c.dispose);
    await c.connect(_host(), 'KEY');
    expect(c.activeBackend, AgentBackendId.opencode);

    final updated = _host(preference: AgentPreference.dsh);
    final endpoint = await c.switchAgent(updated, AgentBackendId.dsh);

    expect(endpoint.backend, AgentBackendId.dsh);
    expect(c.state.phase, ConnectionPhase.ready);
    expect(c.activeBackend, AgentBackendId.dsh);
    expect(c.activeEndpoint?.localPort, 50375);
    expect(session.closedByController, isFalse);
    expect(opencode.calls, 1);
    expect(dsh.calls, 1);
    expect(await const AgentStateStore().lastBackend('h1'), AgentBackendId.dsh);
  });

  test('switchAgent failure keeps the previous backend active', () async {
    final c = controller();
    addTearDown(c.dispose);
    await c.connect(_host(), 'KEY');
    dsh.error = const DshNotInstalledException();

    await expectLater(
      c.switchAgent(_host(preference: AgentPreference.dsh), AgentBackendId.dsh),
      throwsA(isA<DshNotInstalledException>()),
    );

    expect(c.state.phase, ConnectionPhase.ready);
    expect(c.activeBackend, AgentBackendId.opencode);
    expect(c.activeEndpoint?.localPort, 49375);
    expect(session.closedByController, isFalse);
  });

  test('auto selection order is last, opencode, dsh', () {
    final backends = AgentBackends(opencode: opencode, dsh: dsh);
    expect(
      backends.candidates(AgentPreference.auto, null).map((b) => b.id).toList(),
      [AgentBackendId.opencode, AgentBackendId.dsh],
    );
    expect(
      backends
          .candidates(AgentPreference.auto, AgentBackendId.dsh)
          .map((b) => b.id)
          .toList(),
      [AgentBackendId.dsh, AgentBackendId.opencode],
    );
    expect(
      backends
          .candidates(AgentPreference.dsh, AgentBackendId.opencode)
          .map((b) => b.id)
          .toList(),
      [AgentBackendId.dsh],
    );
  });
}
