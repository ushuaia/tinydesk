import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Diameter of every floating ball.
const double floatingBallSize = 56.0;

/// Gap kept between a ball and the screen edges.
const double floatingBallEdge = 12.0;

/// Loads the remembered ball position for [prefix] (`<prefix>.ball.x/y`).
Future<Offset?> loadFloatingBallOffset(String prefix) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final x = prefs.getDouble('$prefix.ball.x');
    final y = prefs.getDouble('$prefix.ball.y');
    if (x != null && y != null) return Offset(x, y);
  } catch (_) {}
  return null;
}

/// Persists the ball position for [prefix].
Future<void> saveFloatingBallOffset(String prefix, Offset offset) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('$prefix.ball.x', offset.dx);
    await prefs.setDouble('$prefix.ball.y', offset.dy);
  } catch (_) {}
}

/// Default position: right edge, [heightFactor] down from the top measured
/// against [bottomLimit] (screen height above insets/keyboard).
Offset defaultFloatingBallOffset(
  Size screen,
  double bottomLimit,
  double heightFactor,
) {
  return Offset(
    screen.width - floatingBallSize - floatingBallEdge,
    bottomLimit * heightFactor,
  );
}

/// Clamps [offset] so the ball stays reachable between [top] and
/// [bottomLimit].
Offset clampFloatingBall(
  Offset offset,
  Size screen,
  double top,
  double bottomLimit,
) {
  final minX = floatingBallEdge;
  final maxX = math.max(
    minX,
    screen.width - floatingBallSize - floatingBallEdge,
  );
  final minY = top + floatingBallEdge;
  final maxY = math.max(
    minY,
    bottomLimit - floatingBallSize - floatingBallEdge,
  );
  return Offset(
    offset.dx.clamp(minX, maxX).toDouble(),
    offset.dy.clamp(minY, maxY).toDouble(),
  );
}
