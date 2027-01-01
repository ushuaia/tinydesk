import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/features/workspace/workspace_scripts.dart';

void main() {
  test('desktop wide layout also widens opencode 2.7 timeline', () {
    expect(workspaceWideLayoutScript, contains('opencode.global.dat:settings.v3'));
    expect(workspaceWideLayoutScript, contains('timelineWidth'));
    expect(workspaceWideLayoutScript, contains("'wide'"));
    expect(workspaceWideLayoutScript, contains('location.reload()'));
  });

  test('desktop wide layout keeps the 2.6 CSS override', () {
    expect(workspaceWideLayoutScript, contains('oc-wide-layout'));
    expect(workspaceWideLayoutScript, contains('scroll-view__viewport'));
  });
}
