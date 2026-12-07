import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/core/connection_state.dart';
import 'package:tinydesk/features/workspace/workspace_page.dart';

void main() {
  testWidgets('the workspace toolbar exposes the todo entry', (tester) async {
    var opened = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: WorkspacePage(
          snapshot: const ConnectionSnapshot(phase: ConnectionPhase.ready),
          body: const SizedBox.expand(),
          onTodo: () => opened++,
        ),
      ),
    );

    await tester.tap(find.byTooltip('To-dos'));
    await tester.pump();

    expect(opened, 1);
  });
}
