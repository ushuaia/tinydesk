import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/data/remote_file.dart';
import 'package:tinydesk/features/documents/document_handle.dart';
import 'package:tinydesk/features/documents/remote_file_browser_page.dart';
import 'package:tinydesk/ssh/tunnel_session.dart';

import '../support/fake_tunnel_session.dart';

class _MarkerSession extends FakeTunnelSession {
  _MarkerSession(this.marker, {super.files});

  final String marker;

  @override
  Future<String> readText(String path) async => marker;
}

class _CaptureHandle extends DocumentHandle {
  _CaptureHandle(this.file, this.session);

  final RemoteFile file;
  final TunnelSession session;

  @override
  String get title => file.name;

  @override
  Widget buildBody(BuildContext context) => Text('body-${file.name}');

  @override
  Future<bool> confirmClose(BuildContext context) async => true;

  @override
  Future<void> close() async {}
}

final _file = RemoteFile(name: 'a.txt', path: '/p/a.txt', isDirectory: false);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('open document handles follow the new tunnel after a swap', (
    tester,
  ) async {
    final a = _MarkerSession('A', files: [_file]);
    final b = _MarkerSession('B', files: [_file]);
    final handles = <_CaptureHandle>[];

    Widget build(FakeTunnelSession session) => MaterialApp(
      home: RemoteFileBrowserPage(
        session: session,
        initialPath: '/p',
        projectRoot: '/p',
        hostId: 'h1',
        floating: false,
        documentHandleFactory:
            ({
              required session,
              required file,
              required hostId,
              required projectRoot,
              required userScope,
            }) {
              final handle = _CaptureHandle(file, session);
              handles.add(handle);
              return handle;
            },
      ),
    );

    await tester.pumpWidget(build(a));
    await tester.pumpAndSettle();
    await tester.tap(find.text('a.txt'));
    await tester.pumpAndSettle();

    expect(handles, hasLength(1));
    expect(await handles.single.session.readText('/p/a.txt'), 'A');

    // The host reconnected and handed the page a fresh tunnel.
    await tester.pumpWidget(build(b));
    await tester.pumpAndSettle();

    expect(await handles.single.session.readText('/p/a.txt'), 'B');
    expect(await handles.single.session.homeDirectory(), isNotEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
