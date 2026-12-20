import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/data/remote_file.dart';
import 'package:tinydesk/features/documents/text_document_view.dart';

import '../support/fake_tunnel_session.dart';

/// Skips starting the editor WebView/server; the close bookkeeping is what
/// this test is about.
class _NoLoadController extends TextDocumentController {
  _NoLoadController({required super.session, required super.file});

  @override
  Future<void> load() async {}
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('closing a text document handle disposes the controller once', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) {
            context = ctx;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    final controller = _NoLoadController(
      session: FakeTunnelSession(),
      file: RemoteFile(name: 'a.txt', path: '/p/a.txt', isDirectory: false),
    );
    final handle = TextDocumentHandle(controller: controller);

    // Confirming a close only asks; it must leave a still-open (or declined)
    // document usable and must not dispose the editor.
    expect(await handle.confirmClose(context), isTrue);
    controller.notifyListeners();

    // The owner then closes the handle; a repeated close is a no-op.
    await handle.close();
    await handle.close();
    handle.dispose();
  });

  testWidgets('declining a dirty close keeps the editor controller alive', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) {
            context = ctx;
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    final controller = _NoLoadController(
      session: FakeTunnelSession(),
      file: RemoteFile(name: 'a.txt', path: '/p/a.txt', isDirectory: false),
    );
    controller.dirty = true;
    final handle = TextDocumentHandle(controller: controller);

    final answer = handle.confirmClose(context);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(await answer, isFalse);
    // A declined close must leave the editor usable (not disposed).
    expect(() => controller.notifyListeners(), returnsNormally);
    controller.dispose();
    handle.dispose();
  });
}
