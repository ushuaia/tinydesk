import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/agent/agent_backend.dart';
import 'package:tinydesk/data/host.dart';
import 'package:tinydesk/data/host_transfer.dart';
import 'package:tinydesk/data/port_allocator.dart';

Host _host({
  String id = 'h1',
  int localPort = 49375,
  AgentPreference preference = AgentPreference.auto,
}) => Host(
  id: id,
  name: 'dev',
  host: '10.0.0.2',
  port: 22,
  username: 'me',
  remotePort: 49374,
  localPort: localPort,
  autoStartServer: true,
  agentPreference: preference,
);

void main() {
  test('legacy host JSON defaults the agent preference to auto', () {
    final legacy = {
      'id': 'h1',
      'name': 'dev',
      'type': 'ssh',
      'host': '10.0.0.2',
      'port': 22,
      'username': 'me',
      'remotePort': 49374,
      'localPort': 49375,
      'autoStartServer': true,
    };
    final host = Host.fromJson(legacy);
    expect(host.agentPreference, AgentPreference.auto);
    expect(host.dshLocalPort, 50375);
  });

  test('agent preference survives JSON roundtrip and copyWith', () {
    final host = _host(preference: AgentPreference.dsh);
    expect(host.toJson()['agentPreference'], 'dsh');
    expect(Host.fromJson(host.toJson()).agentPreference, AgentPreference.dsh);
    expect(host.copyWith(name: 'renamed').agentPreference, AgentPreference.dsh);
  });

  test('dsh port is derived from the opencode port', () {
    expect(_host(localPort: 49375).dshLocalPort, 50375);
    expect(_host(localPort: 65000).dshLocalPort, 64000);
  });

  test('port allocator avoids opencode and derived dsh ports', () {
    const allocator = PortAllocator();
    // h1's derived dsh port (49375) is occupied by h2's local port.
    final hosts = [
      _host(id: 'h1', localPort: 48375),
      _host(id: 'h2', localPort: 49375),
    ];
    expect(allocator.nextAvailable(hosts), isNot(49375));
    expect(allocator.nextAvailable(hosts), isNot(49376 + 1000));
    final picked = allocator.nextAvailable(hosts);
    expect(picked, 49376);
  });

  test('host transfer carries the agent preference', () {
    final data = HostTransferData.fromHost(
      _host(preference: AgentPreference.dsh),
      privateKey: 'KEY',
      passphrase: null,
    );
    expect(data.agentPreference, AgentPreference.dsh);
    final restored = HostTransferData.fromJson(data.toJson());
    expect(restored.agentPreference, AgentPreference.dsh);
  });
}
