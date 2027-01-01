import 'host.dart';

/// Assigns each host a distinct local tunnel port.
///
/// opencode names its session cookie after the port it was paired through
/// (`opencode_session_<port>`), so different ports mean different cookie
/// names — sessions from different hosts coexist instead of overwriting
/// each other, and switching hosts does not require clearing any data.
/// The derived DeepSeek Harness port (`localPort + 1000`) is reserved too.
class PortAllocator {
  const PortAllocator();

  /// Smallest free port at or above [start] that no host in [hosts] uses.
  int nextAvailable(List<Host> hosts, {int start = 49375}) {
    final used = <int>{};
    for (final host in hosts) {
      used.add(host.localPort);
      used.add(host.dshLocalPort);
    }
    bool conflicts(int port) {
      if (used.contains(port)) return true;
      final dsh = port + 1000 <= 65535 ? port + 1000 : port - 1000;
      return used.contains(dsh);
    }

    var port = start;
    while (conflicts(port)) {
      port++;
    }
    return port;
  }
}
