import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/data/remote_file.dart';
import 'package:tinydesk/features/documents/explorer_tree.dart';
import 'package:tinydesk/ssh/tunnel_session.dart';

import '../support/fake_tunnel_session.dart';

/// A tunnel that never answers: exactly what a dropped SSH session looks like
/// to the tree while dartssh2 leaves its futures pending.
class _HangingSession extends FakeTunnelSession {
  @override
  Future<List<RemoteFile>> listDirectory(String path) =>
      Completer<List<RemoteFile>>().future;

  @override
  Future<DateTime?> statModified(String path) => Completer<DateTime?>().future;
}

Widget _tree(TunnelSession session) => MaterialApp(
  home: Scaffold(
    body: ExplorerTree(
      session: session,
      roots: const [
        RemoteFile(name: 'test', path: '/home/test', isDirectory: true),
      ],
      currentPath: '/home/test',
      expandedPaths: const [],
      onDirectorySelected: (_) {},
      onFileSelected: (_) {},
      onExpandedChanged: (_) {},
      autoSync: false,
    ),
  ),
);

void main() {
  testWidgets('a new tunnel replaces a dropped one and the tree recovers', (
    tester,
  ) async {
    await tester.pumpWidget(_tree(_HangingSession()));
    // The initial listing on the dead tunnel is in flight and never finishes.
    await tester.pump(const Duration(milliseconds: 50));

    // Auto reconnect hands the page a brand-new session.
    final healthy = FakeTunnelSession(
      files: const [
        RemoteFile(
          name: 'notes.md',
          path: '/home/test/notes.md',
          isDirectory: false,
        ),
      ],
    );
    await tester.pumpWidget(_tree(healthy));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('notes.md'), findsOneWidget);
  });
}
