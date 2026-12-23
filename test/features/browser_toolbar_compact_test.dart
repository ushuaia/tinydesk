import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/data/browser_session.dart';
import 'package:tinydesk/data/site_store.dart';
import 'package:tinydesk/features/browser/site_browser_page.dart';
import 'package:tinydesk/features/workspace/floating_window_header.dart';

import '../support/fake_remote_fs.dart';

Widget _browserPage() => MaterialApp(
  home: Scaffold(
    body: SiteBrowserPage(
      hostName: 'dev',
      store: SiteStore(hostId: 'h1'),
      tunnel: () => FakeRemoteFs(),
    ),
  ),
);

void _useSize(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<SiteEntry> _seedSite(
  String id,
  String name,
  String host,
  int port,
) async {
  return SiteStore(
    hostId: 'h1',
  ).upsert(SiteEntry(id: id, name: name, targetHost: host, targetPort: port));
}

Future<void> _seedSession(List<String> siteIds, {int active = 0}) async {
  await BrowserSessionStore(hostId: 'h1').save(
    BrowserSessionState(
      tabs: [for (final id in siteIds) BrowserTabState(siteId: id)],
      active: active,
      updatedAt: DateTime.now(),
    ),
  );
}

Future<void> _dispose(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('phone width merges the three top bars into one row', (
    tester,
  ) async {
    _useSize(tester, const Size(360, 640));

    await tester.pumpWidget(_browserPage());
    await tester.pumpAndSettle();

    final toolbar = find.byKey(const ValueKey('browser-toolbar'));
    expect(toolbar, findsOneWidget);
    // No window header and no tab strip above the toolbar on a phone.
    expect(find.byType(FloatingWindowHeader), findsNothing);
    expect(find.byKey(const ValueKey('browser-tab-strip')), findsNothing);
    expect(tester.getTopLeft(toolbar).dy, 0);
    expect(tester.getSize(toolbar).height, 44);

    final back = find.byKey(const ValueKey('browser-back'));
    final forward = find.byKey(const ValueKey('browser-forward'));
    final reload = find.byKey(const ValueKey('browser-reload'));
    final addressButton = find.byKey(const ValueKey('browser-address-button'));
    final tabMenu = find.byKey(const ValueKey('browser-tab-menu'));

    // All three nav buttons stay visible at the compact size.
    for (final finder in [back, forward, reload]) {
      expect(finder, findsOneWidget);
      final size = tester.getSize(finder);
      expect(size.width, 30);
      expect(size.height, 30);
    }
    expect(addressButton, findsOneWidget);
    expect(tabMenu, findsOneWidget);
    expect(find.text('Tap to show address'), findsOneWidget);
    expect(
      find.descendant(of: tabMenu, matching: find.byIcon(Icons.filter_none)),
      findsOneWidget,
    );
    // Every button in the compact row shares the 30px height.
    expect(tester.getSize(addressButton).height, 30);
    expect(tester.getSize(tabMenu).height, 30);
    expect(
      find.descendant(of: toolbar, matching: find.byType(TextField)),
      findsNothing,
    );

    // Chrome order: ← → ⟳ [address button] [tab menu].
    final backX = tester.getCenter(back).dx;
    final forwardX = tester.getCenter(forward).dx;
    final reloadX = tester.getCenter(reload).dx;
    final addressBox = tester.getRect(addressButton);
    final tabBox = tester.getRect(tabMenu);
    expect(backX, lessThan(forwardX));
    expect(forwardX, lessThan(reloadX));
    expect(reloadX, lessThan(addressBox.left));
    expect(addressBox.right, lessThanOrEqualTo(tabBox.left));
    expect(tabBox.right, lessThanOrEqualTo(360));

    // 4 (padding) + 30*3 (buttons) + 2 (gap) = 96; the address button takes
    // the rest up to the 30px tab button, the 2px gap and the 4px padding.
    expect(addressBox.left, 96);
    expect(addressBox.width, closeTo(360 - 96 - 2 - 30 - 4, 0.01));

    await _dispose(tester);
  });

  testWidgets('phone address button opens an overlay editor and × cancels', (
    tester,
  ) async {
    _useSize(tester, const Size(360, 640));
    await _seedSite('a', 'Grafana', '192.168.1.10', 3000);
    await _seedSession(['a']);

    await tester.pumpWidget(_browserPage());
    await tester.pumpAndSettle();

    // Default compact state: an address button, not a URL/input.
    expect(find.byKey(const ValueKey('browser-address-button')), findsOne);
    expect(find.text('Tap to show address'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('browser-toolbar')),
        matching: find.byType(TextField),
      ),
      findsNothing,
    );

    await tester.tap(find.byKey(const ValueKey('browser-address-button')));
    await tester.pumpAndSettle();

    final field = find.descendant(
      of: find.byKey(const ValueKey('browser-toolbar')),
      matching: find.byType(TextField),
    );
    expect(field, findsOneWidget);
    final textField = tester.widget<TextField>(field);
    expect(textField.controller!.text, 'http://192.168.1.10:3000');
    expect(textField.focusNode!.hasFocus, isTrue);
    expect(
      textField.controller!.selection,
      const TextSelection(baseOffset: 0, extentOffset: 24),
    );
    // The editor covers the nav and tab buttons on the same row.
    expect(find.byKey(const ValueKey('browser-back')), findsNothing);
    expect(find.byKey(const ValueKey('browser-forward')), findsNothing);
    expect(find.byKey(const ValueKey('browser-reload')), findsNothing);
    expect(find.byKey(const ValueKey('browser-tab-menu')), findsNothing);
    expect(find.byKey(const ValueKey('browser-address-close')), findsOne);

    // Type a draft, then cancel: the draft is discarded.
    await tester.enterText(field, 'http://10.0.0.9/other');
    await tester.tap(find.byKey(const ValueKey('browser-address-close')));
    await tester.pumpAndSettle();

    expect(field, findsNothing);
    expect(find.byKey(const ValueKey('browser-address-button')), findsOne);
    expect(find.byKey(const ValueKey('browser-back')), findsOne);

    // Reopening shows the active tab's real address again.
    await tester.tap(find.byKey(const ValueKey('browser-address-button')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(
            find.descendant(
              of: find.byKey(const ValueKey('browser-toolbar')),
              matching: find.byType(TextField),
            ),
          )
          .controller!
          .text,
      'http://192.168.1.10:3000',
    );

    await _dispose(tester);
  });

  testWidgets('phone address editor submits and collapses on navigation', (
    tester,
  ) async {
    _useSize(tester, const Size(360, 640));
    await _seedSite('a', 'Grafana', '192.168.1.10', 3000);

    await tester.pumpWidget(_browserPage());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('browser-address-button')));
    await tester.pumpAndSettle();

    final field = find.descendant(
      of: find.byKey(const ValueKey('browser-toolbar')),
      matching: find.byType(TextField),
    );
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(find.text('Type a site address'), findsOneWidget);

    await tester.enterText(field, '192.168.1.10:3000');
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();

    // Navigation closed the editor and opened a tab for the saved site.
    expect(field, findsNothing);
    expect(find.byKey(const ValueKey('browser-address-button')), findsOne);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('browser-tab-menu')),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );

    await _dispose(tester);
  });

  testWidgets('phone tab menu lists, switches, closes and creates tabs', (
    tester,
  ) async {
    _useSize(tester, const Size(360, 640));
    await _seedSite('a', 'Grafana', '192.168.1.10', 3000);
    await _seedSite('b', 'Jupyter', '192.168.1.11', 8888);
    await _seedSession(['a', 'b']);

    await tester.pumpWidget(_browserPage());
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('browser-tab-menu')),
        matching: find.text('2'),
      ),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('browser-tab-menu')));
    await tester.pumpAndSettle();

    final sheet = find.byKey(const ValueKey('browser-tabs-sheet'));
    expect(sheet, findsOneWidget);
    expect(find.text('Tabs'), findsOneWidget);
    expect(find.text('Grafana'), findsOneWidget);
    expect(find.text('Jupyter'), findsOneWidget);
    expect(find.byKey(const ValueKey('browser-sheet-new-tab')), findsOne);

    // Switch to Grafana: sheet closes and the address editor prefills it.
    await tester.tap(find.text('Grafana'));
    await tester.pumpAndSettle();
    expect(sheet, findsNothing);

    await tester.tap(find.byKey(const ValueKey('browser-address-button')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(
            find.descendant(
              of: find.byKey(const ValueKey('browser-toolbar')),
              matching: find.byType(TextField),
            ),
          )
          .controller!
          .text,
      'http://192.168.1.10:3000',
    );
    await tester.tap(find.byKey(const ValueKey('browser-address-close')));
    await tester.pumpAndSettle();

    // Close the second tab from the sheet; the sheet stays to manage the rest.
    await tester.tap(find.byKey(const ValueKey('browser-tab-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('browser-sheet-close-1')));
    await tester.pumpAndSettle();
    expect(sheet, findsOneWidget);
    expect(find.text('Jupyter'), findsNothing);
    expect(find.text('Grafana'), findsOneWidget);

    // New tab goes to the home site list with a single top row and a FAB.
    await tester.tap(find.byKey(const ValueKey('browser-sheet-new-tab')));
    await tester.pumpAndSettle();
    expect(sheet, findsNothing);
    expect(find.byKey(const ValueKey('browser-add-site')), findsOneWidget);
    expect(find.byType(FloatingWindowHeader), findsNothing);
    expect(find.byKey(const ValueKey('browser-tab-strip')), findsNothing);

    // The FAB still opens the add-site dialog on the phone layout.
    await tester.tap(find.byKey(const ValueKey('browser-add-site')));
    await tester.pumpAndSettle();
    expect(find.text('New site'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    await _dispose(tester);
  });

  testWidgets('wide browser keeps the header, tab strip and address pill', (
    tester,
  ) async {
    _useSize(tester, const Size(800, 600));
    await _seedSite('a', 'Grafana', '192.168.1.10', 3000);
    await _seedSite('b', 'Jupyter', '192.168.1.11', 8888);
    await _seedSession(['a', 'b']);

    await tester.pumpWidget(_browserPage());
    await tester.pumpAndSettle();

    expect(find.byType(FloatingWindowHeader), findsOneWidget);
    expect(find.byKey(const ValueKey('browser-tab-strip')), findsOneWidget);
    expect(find.byKey(const ValueKey('browser-new-tab')), findsOneWidget);
    expect(find.byKey(const ValueKey('browser-tab-menu')), findsNothing);
    expect(find.byKey(const ValueKey('browser-address-button')), findsNothing);

    final toolbar = find.byKey(const ValueKey('browser-toolbar'));
    // 40 header + 44 tab strip above the toolbar.
    expect(tester.getTopLeft(toolbar).dy, 84);
    expect(
      find.descendant(of: toolbar, matching: find.byType(TextField)),
      findsOneWidget,
    );

    await _dispose(tester);
  });

  testWidgets('wide toolbar keeps the regular button size', (tester) async {
    _useSize(tester, const Size(800, 600));

    await tester.pumpWidget(_browserPage());
    await tester.pumpAndSettle();

    final back = find.byKey(const ValueKey('browser-back'));
    final address = find.descendant(
      of: find.byKey(const ValueKey('browser-toolbar')),
      matching: find.byType(TextField),
    );

    expect(find.byType(FloatingWindowHeader), findsOneWidget);
    expect(find.byKey(const ValueKey('browser-tab-strip')), findsNothing);
    expect(tester.getSize(back).width, 36);
    // 6 (padding) + 36*3 (buttons) + 4 (gap) = 118.
    expect(tester.getTopLeft(address).dx, 118);
    expect(tester.getSize(address).width, 800 - 118 - 6);

    await _dispose(tester);
  });
}
