import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/data/site_store.dart';
import 'package:tinydesk/features/browser/site_browser_page.dart';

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

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('phone-width toolbar keeps all buttons at a compact size', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_browserPage());
    await tester.pumpAndSettle();

    final toolbar = find.byKey(const ValueKey('browser-toolbar'));
    final back = find.byKey(const ValueKey('browser-back'));
    final forward = find.byKey(const ValueKey('browser-forward'));
    final reload = find.byKey(const ValueKey('browser-reload'));

    // All three buttons stay, even when disabled.
    expect(back, findsOneWidget);
    expect(forward, findsOneWidget);
    expect(reload, findsOneWidget);

    for (final finder in [back, forward, reload]) {
      final size = tester.getSize(finder);
      expect(size.width, 30);
      expect(size.height, 30);
    }

    final address = find.descendant(
      of: toolbar,
      matching: find.byType(TextField),
    );
    // 4 (padding) + 30*3 (buttons) + 2 (gap) = 96; pill takes the rest.
    expect(tester.getTopLeft(address).dx, 96);
    expect(tester.getSize(address).width, 360 - 96 - 4);
  });

  testWidgets('wide toolbar keeps the regular button size', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_browserPage());
    await tester.pumpAndSettle();

    final back = find.byKey(const ValueKey('browser-back'));
    final address = find.descendant(
      of: find.byKey(const ValueKey('browser-toolbar')),
      matching: find.byType(TextField),
    );

    expect(tester.getSize(back).width, 36);
    // 6 (padding) + 36*3 (buttons) + 4 (gap) = 118.
    expect(tester.getTopLeft(address).dx, 118);
    expect(tester.getSize(address).width, 800 - 118 - 6);
  });
}
