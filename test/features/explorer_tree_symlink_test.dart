import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/data/remote_file.dart';
import 'package:tinydesk/features/documents/explorer_tree.dart';
import 'package:tinydesk/ssh/sftp_directory.dart';

import '../support/fake_tunnel_session.dart';

const _dirMode = 0x4000; // 040000
const _fileMode = 0x8000; // 100000
const _linkMode = 0xA000; // 120000

SftpFileAttrs _attrs(int mode) => SftpFileAttrs(mode: SftpFileMode.value(mode));

SftpName _entry(String name, int mode) =>
    SftpName(filename: name, longname: name, attr: _attrs(mode));

/// Emulates the SFTP side: READDIR returns link attributes, while stat(path)
/// follows the link to its target.
class _SymlinkSftpSession extends FakeTunnelSession {
  _SymlinkSftpSession(this._listings, this._targets);

  final Map<String, List<SftpName>> _listings;
  final Map<String, SftpFileAttrs> _targets;

  @override
  Future<List<RemoteFile>> listDirectory(String path) async {
    final names = _listings[path] ?? const [];
    return buildSftpDirectoryListing(
      names: names,
      pathOf: (name) => path == '/' ? '/$name' : '$path/$name',
      stat: (candidate) async {
        final attrs = _targets[candidate];
        if (attrs == null) throw Exception('unresolvable symlink');
        return attrs;
      },
    );
  }
}

void main() {
  testWidgets('symlinked folders expand in the file tree', (tester) async {
    final session = _SymlinkSftpSession(
      {
        '/project': [_entry('linked', _linkMode)],
        '/project/linked': [
          _entry('inner', _dirMode),
          _entry('inside.txt', _fileMode),
        ],
        '/project/linked/inner': [_entry('nestedlink', _linkMode)],
        '/project/linked/inner/nestedlink': [
          _entry('deepfolder', _dirMode),
          _entry('leaf.txt', _fileMode),
        ],
        '/project/linked/inner/nestedlink/deepfolder': [
          _entry('deep.txt', _fileMode),
        ],
      },
      {
        '/project/linked': _attrs(_dirMode),
        '/project/linked/inner/nestedlink': _attrs(_dirMode),
      },
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ExplorerTree(
            session: session,
            roots: const [
              RemoteFile(name: 'project', path: '/project', isDirectory: true),
            ],
            currentPath: '/project',
            expandedPaths: const [],
            onDirectorySelected: (_) {},
            onFileSelected: (_) {},
            onExpandedChanged: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // A symlinked folder is listed and expands into its target's children.
    expect(find.text('linked'), findsOneWidget);
    expect(find.text('inner'), findsNothing);
    await tester.tap(find.text('linked'));
    await tester.pumpAndSettle();
    expect(find.text('inner'), findsOneWidget);
    expect(find.text('inside.txt'), findsOneWidget);

    // Nested folders inside it keep expanding, including another link.
    await tester.tap(find.text('inner'));
    await tester.pumpAndSettle();
    expect(find.text('nestedlink'), findsOneWidget);
    await tester.tap(find.text('nestedlink'));
    await tester.pumpAndSettle();
    expect(find.text('deepfolder'), findsOneWidget);
    expect(find.text('leaf.txt'), findsOneWidget);

    await tester.tap(find.text('deepfolder'));
    await tester.pumpAndSettle();
    expect(find.text('deep.txt'), findsOneWidget);
  });
}
