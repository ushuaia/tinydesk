import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/core/version_compare.dart';

void main() {
  test('orders numeric versions', () {
    expect(compareVersions('0.1.5-rc.2', '0.4.0-rc.2'), lessThan(0));
    expect(compareVersions('2.7.0', '2.6.7'), greaterThan(0));
    expect(compareVersions('1.2.3', '1.2.3'), 0);
    expect(compareVersions('v1.2.3', '1.2.3'), 0);
  });

  test('orders pre-release identifiers', () {
    expect(compareVersions('0.4.0-rc.1', '0.4.0-rc.2'), lessThan(0));
    expect(compareVersions('0.4.0-rc.2', '0.4.0-rc.10'), lessThan(0));
    expect(compareVersions('0.4.0-rc.2', '0.4.0'), lessThan(0));
    expect(compareVersions('0.4.0-alpha', '0.4.0-beta'), lessThan(0));
    expect(compareVersions('0.4.0-rc.2+build1', '0.4.0-rc.2'), 0);
  });
}
