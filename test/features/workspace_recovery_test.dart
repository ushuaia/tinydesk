import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/features/workspace/workspace_recovery.dart';

void main() {
  final t0 = DateTime(2026, 12, 2, 9, 0, 0);

  test('one automatic step, then asks the user', () {
    final r = WorkspaceRecovery(cooldown: const Duration(seconds: 4));
    expect(r.onUnhealthy(now: t0).action, RecoveryAction.recover);
    expect(
      r.onUnhealthy(now: t0.add(const Duration(seconds: 5))).action,
      RecoveryAction.needsUser,
    );
    expect(r.exhausted, isTrue);
  });

  test('debounces a burst of errors inside the cooldown window', () {
    final r = WorkspaceRecovery(cooldown: const Duration(seconds: 4));
    expect(r.onUnhealthy(now: t0).action, RecoveryAction.recover);
    expect(
      r.onUnhealthy(now: t0.add(const Duration(seconds: 1))).action,
      RecoveryAction.none,
    );
    expect(
      r.onUnhealthy(now: t0.add(const Duration(seconds: 5))).action,
      RecoveryAction.needsUser,
    );
  });

  test('a healthy report resets the cycle', () {
    final r = WorkspaceRecovery(cooldown: const Duration(seconds: 4));
    r.onUnhealthy(now: t0);
    r.onHealthy();
    expect(r.level, 0);
    expect(
      r.onUnhealthy(now: t0.add(const Duration(seconds: 10))).action,
      RecoveryAction.recover,
    );
  });
}
