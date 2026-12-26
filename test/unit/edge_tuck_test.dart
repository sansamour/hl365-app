import 'package:flutter_test/flutter_test.dart';
import 'package:navbridge/overlay/edge_tuck.dart';

/// A bubble of 82 x 260 on a screen of 400 x 800; x counts from the right.
BubblePlace _drop(double x, double y, [TuckSide was = TuckSide.none]) =>
    placeAfterDrag(
      was: was,
      x: x,
      y: y,
      width: 82,
      height: 260,
      screenWidth: 400,
      screenHeight: 800,
    );

void main() {
  test('stays where it is dropped, fully on the screen', () {
    final p = _drop(150, 300);
    expect((p.side, p.x, p.y), (TuckSide.none, 150, 300));
    // a little over the edge, or below the bottom: back in
    expect(_drop(-8, 700).x, 0);
    expect(_drop(-8, 700).y, 800 - kBottomGap - 260);
    expect(_drop(326, -40).x, 318);
    expect(_drop(326, -40).y, kTopGap);
  });

  test('pushed over an edge it becomes a tab there', () {
    final r = _drop(-16, 300);
    expect((r.side, r.x, r.y), (TuckSide.right, 0, 300));
    final l = _drop(334, 300);
    expect((l.side, l.x, l.y), (TuckSide.left, 400 - kTabWidth, 300));
  });

  test('the tab slides along its edge and opens when pulled away', () {
    expect(_drop(10, 500, TuckSide.right).side, TuckSide.right);
    expect(_drop(10, 500, TuckSide.right).x, 0);
    expect(_drop(10, 790, TuckSide.right).y, 800 - kBottomGap - kTabHeight);
    final r = _drop(60, 100, TuckSide.right);
    expect((r.side, r.x), (TuckSide.none, 60));
    final l = _drop(400 - kTabWidth - 60, 100, TuckSide.left);
    expect((l.side, l.x), (TuckSide.none, 400 - 82 - 60));
    expect(_drop(400 - kTabWidth + 5, 100, TuckSide.left).side, TuckSide.left);
  });

  test('only the sides tuck: over the bottom it stays open, whole', () {
    final p = _drop(150, 760);
    expect(p.side, TuckSide.none);
    expect(p.x, 150);
    expect(p.y + 260, lessThanOrEqualTo(800 - kBottomGap));
    // higher than the screen: at least its top shows
    expect(keepBetweenBars(300, 900, 800), kTopGap);
  });
}
