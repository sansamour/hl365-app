/// Where the floating bubble goes when the finger lets go of it: pushed over the
/// left or right edge it becomes a small tab there (what iOS does with its
/// picture-in-picture window by itself).
///
/// All in dp. [x] is measured from the RIGHT edge of the screen to the right
/// edge of the window — the window is anchored top-right.
library;

import 'dart:math' as math;

enum TuckSide { none, left, right }

/// Size of the tab at the edge.
const double kTabWidth = 38;
const double kTabHeight = 104;

/// How far past the edge the bubble must be pushed. Small: the window lags a
/// slow finger (the plugin drops fractions of a pixel at every step).
const double kTuckOver = 12;

/// Kept free at the top and bottom: the status bar and the navigation bar. A
/// window under one of them is squeezed by the system and loses part of itself.
const double kTopGap = 28;
const double kBottomGap = 52;

/// Where a window of [height] may stand, for a wish [y].
double keepBetweenBars(double y, double height, double screenHeight) => y
    .clamp(kTopGap, math.max(kTopGap, screenHeight - kBottomGap - height))
    .toDouble();

/// A tab pulled this far away from its edge opens.
const double kPullOut = 24;

class BubblePlace {
  const BubblePlace(this.side, this.x, this.y);
  final TuckSide side;
  final double x;
  final double y;
}

/// [was] = how the window was while it was dragged; [width] and [height] are
/// those of the OPEN bubble, [scale] applies to the tab.
BubblePlace placeAfterDrag({
  required TuckSide was,
  required double x,
  required double y,
  required double width,
  required double height,
  required double screenWidth,
  required double screenHeight,
  double scale = 1,
}) {
  final tab = kTabWidth * scale;
  double top(double h) => keepBetweenBars(y, h, screenHeight);
  BubblePlace tucked(TuckSide side) => BubblePlace(
    side,
    side == TuckSide.right ? 0 : screenWidth - tab,
    top(kTabHeight * scale),
  );
  BubblePlace open(double at) => BubblePlace(
    TuckSide.none,
    at.clamp(0, math.max(0, screenWidth - width)).toDouble(),
    top(height),
  );

  if (was == TuckSide.right) return x > kPullOut ? open(x) : tucked(was);
  if (was == TuckSide.left) {
    final pulled = screenWidth - tab - x;
    return pulled > kPullOut ? open(screenWidth - width - pulled) : tucked(was);
  }
  if (-x > kTuckOver) return tucked(TuckSide.right);
  if (x + width - screenWidth > kTuckOver) return tucked(TuckSide.left);
  return open(x);
}
