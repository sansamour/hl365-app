import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:navbridge/core/latest_frame_queue.dart';

Uint8List _f(int type, int value) =>
    Uint8List.fromList([0xAA, 0x55, type, 1, 0, value]);

void main() {
  test('one frame in flight, newest per type wins, types take turns', () async {
    final sent = <List<int>>[];
    var inFlight = 0;
    var maxInFlight = 0;
    final q = LatestFrameQueue((f) async {
      inFlight++;
      if (inFlight > maxInFlight) maxInFlight = inFlight;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      inFlight--;
      sent.add([f[2], f[5]]);
      return true;
    });

    final results = <Future<bool>>[];
    for (var tick = 0; tick < 50; tick++) {
      for (final type in [2, 3, 4]) {
        results.add(q.add(_f(type, tick)));
      }
      expect(q.length, lessThanOrEqualTo(3));
    }
    expect(await Future.wait(results), everyElement(isTrue));

    expect(maxInFlight, 1);
    expect(sent, [
      [2, 0], // already on its way when the newer ones came
      [3, 49],
      [4, 49],
      [2, 49],
    ]);
  });

  test('a failed or throwing send does not stop the queue', () async {
    var n = 0;
    final q = LatestFrameQueue((f) async {
      n++;
      if (n == 1) throw StateError('link');
      return n != 2;
    });
    final r = await Future.wait([
      q.add(_f(1, 0)),
      q.add(_f(2, 0)),
      q.add(_f(3, 0)),
    ]);
    expect(r, [false, false, true]);
    expect(await q.add(_f(1, 1)), isTrue);
  });

  test('clear drops what waits and the queue still works afterwards', () async {
    final gate = Completer<bool>();
    var first = true;
    final q = LatestFrameQueue((f) {
      if (first) {
        first = false;
        return gate.future;
      }
      return Future.value(true);
    });
    final a = q.add(_f(1, 0));
    final b = q.add(_f(2, 0));
    q.clear();
    expect(await b, isFalse);
    expect(q.length, 0);
    gate.complete(true);
    expect(await a, isTrue);
    expect(await q.add(_f(2, 1)), isTrue);
  });
}
