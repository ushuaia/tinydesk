import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinydesk/features/workspace/floating_ball.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('default offset sits at the right edge', () {
    final offset = defaultFloatingBallOffset(const Size(400, 800), 800, 0.5);
    expect(
      offset,
      const Offset(400 - floatingBallSize - floatingBallEdge, 400),
    );
  });

  test('clampFloatingBall keeps the ball on screen', () {
    const screen = Size(400, 800);
    expect(
      clampFloatingBall(const Offset(-50, -50), screen, 20, 800),
      const Offset(12, 32),
    );
    expect(
      clampFloatingBall(const Offset(999, 999), screen, 20, 800),
      const Offset(
        400 - floatingBallSize - 12,
        800 - floatingBallSize - 12,
      ),
    );
  });

  test('load and save round-trip the ball position', () async {
    expect(await loadFloatingBallOffset('test'), isNull);
    await saveFloatingBallOffset('test', const Offset(120, 340));
    expect(await loadFloatingBallOffset('test'), const Offset(120, 340));
  });
}
