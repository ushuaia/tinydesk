import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/features/documents/floating_file_browser_shell.dart';

class _CountingContent extends StatefulWidget {
  const _CountingContent({required this.onInit});

  final VoidCallback onInit;

  @override
  State<_CountingContent> createState() => _CountingContentState();
}

class _CountingContentState extends State<_CountingContent> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) =>
      const SizedBox.expand(key: Key('content'));
}

void main() {
  Widget wrap({required bool visible, required bool expanded, Widget? child}) {
    return MaterialApp(
      home: Stack(
        children: [
          FloatingFileBrowserShell(
            visible: visible,
            expanded: expanded,
            child: child ?? const SizedBox.expand(key: Key('content')),
          ),
        ],
      ),
    );
  }

  testWidgets('hides everything when not visible', (tester) async {
    await tester.pumpWidget(wrap(visible: false, expanded: false));
    expect(find.byKey(const Key('content')), findsNothing);
  });

  testWidgets('minimized keeps the window subtree mounted but hidden', (
    tester,
  ) async {
    await tester.pumpWidget(wrap(visible: true, expanded: false));
    final window = tester.widget<Visibility>(
      find
          .ancestor(
            of: find.byKey(const Key('content')),
            matching: find.byType(Visibility),
          )
          .first,
    );
    expect(window.visible, isFalse);
  });

  testWidgets('shows the window when expanded', (tester) async {
    await tester.pumpWidget(wrap(visible: true, expanded: true));
    expect(find.byKey(const Key('content')), findsOneWidget);
  });

  testWidgets('minimizing keeps the window subtree alive', (tester) async {
    var inits = 0;
    final child = _CountingContent(onInit: () => inits++);

    await tester.pumpWidget(wrap(visible: true, expanded: true, child: child));
    expect(inits, 1);

    await tester.pumpWidget(wrap(visible: true, expanded: false, child: child));
    await tester.pump();

    await tester.pumpWidget(wrap(visible: true, expanded: true, child: child));
    await tester.pump();
    expect(inits, 1);
  });

  testWidgets('dialogs opened inside the window find a Navigator', (
    tester,
  ) async {
    // Mirror app.dart: the shell is a sibling of the MaterialApp Navigator,
    // so the window must bring its own Navigator for dialogs and menus.
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => Stack(
          children: [
            if (child != null) Positioned.fill(child: child),
            FloatingFileBrowserShell(
              visible: true,
              expanded: true,
              child: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => const AlertDialog(content: Text('dialog')),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ],
        ),
        home: const SizedBox.shrink(),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('dialog'), findsOneWidget);
  });
}
