import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/core/connection_controller.dart';
import 'package:tinydesk/core/connection_state.dart';
import 'package:tinydesk/data/browser_session.dart';
import 'package:tinydesk/data/host.dart';
import 'package:tinydesk/data/site_store.dart';
import 'package:tinydesk/features/browser/site_browser_page.dart';
import 'package:tinydesk/ssh/ssh_errors.dart';
import 'package:tinydesk/ssh/tunnel_session.dart';

import '../support/fake_tunnel_session.dart';

const _host = Host(
  id: 'h1',
  name: 'dev',
  type: 'ssh',
  host: 'example.com',
  port: 22,
  username: 'u',
  remotePort: 49374,
  localPort: 49375,
  autoStartServer: false,
);

/// Records the forwarded tunnels and which forward closers were invoked.
class _ForwardRecorder {
  final List<TunnelSession> openedOn = [];
  final List<int> closed = [];

  Future<ForwardCloser> open(TunnelSession tunnel, SiteEntry site) async {
    openedOn.add(tunnel);
    final index = openedOn.length;
    return () async {
      closed.add(index);
    };
  }
}

/// Seeds one saved site and a restored session tab so opening the page boots
/// straight into an open tab.
Future<void> _seedTab() async {
  final store = SiteStore(hostId: 'h1');
  final site = await store.upsert(
    const SiteEntry(
      id: 'a',
      name: 'Grafana',
      targetHost: '192.168.1.10',
      targetPort: 3000,
    ),
  );
  await BrowserSessionStore(hostId: 'h1').save(
    BrowserSessionState(
      tabs: [BrowserTabState(siteId: site.id)],
      active: 0,
      updatedAt: DateTime.now(),
    ),
  );
}

Future<void> _pumpPage(
  WidgetTester tester,
  ConnectionController connection, {
  Future<void> Function()? onReconnect,
  SiteForwardOpener? openForward,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SiteBrowserPage(
          hostName: 'dev',
          store: SiteStore(hostId: 'h1'),
          tunnel: () => connection.session,
          connection: connection,
          onReconnect: onReconnect,
          openForward: openForward,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// Unmounts the page (so its listener detaches) and stops the connection's
/// keep-alive timer before the test's pending-timer check runs.
Future<void> _teardown(WidgetTester tester, ConnectionController c) async {
  await tester.pumpWidget(const SizedBox());
  c.dispose();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('a refresh after the link drops reconnects and rebinds', (
    tester,
  ) async {
    await _seedTab();
    final tunnels = <FakeTunnelSession>[];
    final connection = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, pass, onUnknown, onChanged) async {
        final tunnel = FakeTunnelSession();
        tunnels.add(tunnel);
        return tunnel;
      },
    );
    await connection.connect(_host, 'key');
    final tunnel1 = tunnels.single;

    final recorder = _ForwardRecorder();
    var reconnects = 0;
    await _pumpPage(
      tester,
      connection,
      onReconnect: () async {
        reconnects++;
        await connection.connect(_host, 'key');
      },
      openForward: recorder.open,
    );
    expect(recorder.openedOn, [tunnel1]);

    // The SSH link drops.
    await tunnel1.close();
    await tester.pump();
    expect(connection.session, isNull);
    expect(connection.state.phase, ConnectionPhase.failed);

    // Refreshing finds the link down, reconnects, closes the dead forward
    // and opens a new one on the new tunnel.
    await tester.tap(find.byKey(const ValueKey('browser-reload')));
    await tester.pumpAndSettle();

    expect(reconnects, 1);
    expect(tunnels, hasLength(2));
    expect(recorder.openedOn, [tunnel1, tunnels[1]]);
    expect(recorder.closed, [1]);
    await _teardown(tester, connection);
  });

  testWidgets('refreshing shows the reconnecting state until the tunnel is '
      'back', (tester) async {
    await _seedTab();
    final gate = Completer<void>();
    final tunnels = <FakeTunnelSession>[];
    final connection = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, pass, onUnknown, onChanged) async {
        if (tunnels.isNotEmpty) await gate.future;
        final tunnel = FakeTunnelSession();
        tunnels.add(tunnel);
        return tunnel;
      },
    );
    await connection.connect(_host, 'key');
    final tunnel1 = tunnels.single;

    final recorder = _ForwardRecorder();
    await _pumpPage(
      tester,
      connection,
      onReconnect: () => connection.connect(_host, 'key'),
      openForward: recorder.open,
    );

    await tunnel1.close();
    await tester.pump();
    expect(connection.session, isNull);

    await tester.tap(find.byKey(const ValueKey('browser-reload')));
    await tester.pump();
    expect(find.text('Reconnecting…'), findsOneWidget);
    expect(recorder.openedOn, [tunnel1]);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('Reconnecting…'), findsNothing);
    expect(recorder.openedOn, [tunnel1, tunnels[1]]);
    expect(recorder.closed, [1]);
    await _teardown(tester, connection);
  });

  testWidgets('a refresh during the retry cooldown waits before dialling', (
    tester,
  ) async {
    await _seedTab();
    var clock = DateTime(2026, 1, 1, 12);
    var attempts = 0;
    final connection = ConnectionController(
      retryCooldown: const Duration(seconds: 5),
      now: () => clock,
      opener: (host, key, pass, onUnknown, onChanged) async {
        attempts++;
        throw const SshAuthFailed('key rejected');
      },
    );

    final recorder = _ForwardRecorder();
    await _pumpPage(
      tester,
      connection,
      onReconnect: () => connection.connect(_host, 'key'),
      openForward: recorder.open,
    );
    // The boot load dialled once and failed; the failure is on screen.
    expect(attempts, 1);
    expect(find.textContaining('key rejected'), findsOneWidget);

    // Refreshing right away is inside the 5s cooldown: it waits, no dial yet.
    await tester.tap(find.byKey(const ValueKey('browser-reload')));
    await tester.pump();
    expect(attempts, 1);
    expect(find.text('Reconnecting…'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    expect(attempts, 1);

    // Once the cooldown has elapsed the retry dials again without another tap.
    clock = clock.add(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.textContaining('key rejected'), findsOneWidget);
    await _teardown(tester, connection);
  });

  testWidgets('a refresh rebinds a forward left on an earlier tunnel', (
    tester,
  ) async {
    await _seedTab();
    final tunnels = <FakeTunnelSession>[];
    final connection = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, pass, onUnknown, onChanged) async {
        final tunnel = FakeTunnelSession();
        tunnels.add(tunnel);
        return tunnel;
      },
    );
    await connection.connect(_host, 'key');
    final tunnel1 = tunnels.single;

    final recorder = _ForwardRecorder();
    var reconnects = 0;
    var live = tunnel1;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SiteBrowserPage(
            hostName: 'dev',
            store: SiteStore(hostId: 'h1'),
            tunnel: () => live,
            connection: connection,
            onReconnect: () async {
              reconnects++;
            },
            openForward: recorder.open,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(recorder.openedOn, [tunnel1]);

    // The host now exposes a different session while the page still holds the
    // forward from the old one.
    final tunnel2 = FakeTunnelSession();
    live = tunnel2;

    await tester.tap(find.byKey(const ValueKey('browser-reload')));
    await tester.pumpAndSettle();

    expect(reconnects, 0);
    expect(recorder.openedOn, [tunnel1, tunnel2]);
    expect(recorder.closed, [1]);
    await _teardown(tester, connection);
  });

  testWidgets('an automatic reconnect rebinds forwards for open tabs', (
    tester,
  ) async {
    await _seedTab();
    final tunnels = <FakeTunnelSession>[];
    final connection = ConnectionController(
      retryCooldown: Duration.zero,
      opener: (host, key, pass, onUnknown, onChanged) async {
        final tunnel = FakeTunnelSession();
        tunnels.add(tunnel);
        return tunnel;
      },
    );
    await connection.connect(_host, 'key');
    final tunnel1 = tunnels.single;

    final recorder = _ForwardRecorder();
    await _pumpPage(tester, connection, openForward: recorder.open);
    expect(recorder.openedOn, [tunnel1]);

    // The tunnel dies while the page is open; the controller's bounded auto
    // reconnect fires after 2s.
    await tunnel1.close();
    await tester.pump();
    expect(connection.state.phase, ConnectionPhase.failed);

    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    expect(tunnels, hasLength(2));
    expect(connection.state.phase, ConnectionPhase.ready);
    expect(recorder.openedOn, [tunnel1, tunnels[1]]);
    expect(recorder.closed, [1]);
    await _teardown(tester, connection);
  });
}
