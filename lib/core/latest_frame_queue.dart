/// Send queue for the display link: ONE frame in flight, and per frame type
/// only the NEWEST one waiting.
///
/// Why: a BLE write with response takes ~0.2 s on a slow Android tablet, while
/// navigation produces 6+ frames per tick. flutter_blue_plus queues every
/// write behind a mutex, and a caller that gives up (`.timeout`) does not take
/// its write back out of that queue — so the backlog only grew: 207 timeouts
/// and 0 frames delivered in 20 s (Masstel Tab 8A -> 28P, 2026-12-26).
/// Every frame replaces the previous one of its type on the board, so a waiting
/// frame that has a newer sibling is worthless and is dropped here.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

class _Waiting {
  _Waiting(this.frame);
  final Uint8List frame;
  final Completer<bool> done = Completer<bool>();
}

class LatestFrameQueue {
  LatestFrameQueue(this._send);

  /// Delivers one frame; true when it went out. Must not throw forever: an
  /// exception counts as "not sent" and the queue moves on.
  final Future<bool> Function(Uint8List frame) _send;

  /// Insertion-ordered: types take turns, a replaced frame keeps its turn.
  final Map<int, _Waiting> _waiting = {};
  bool _busy = false;

  /// Frames that must ALL arrive, in order (sound for the display). They take
  /// four turns for every turn of the ones above, so neither side starves.
  final Queue<_Waiting> _bulk = Queue();
  int _bulkTurns = 0;

  /// Frames waiting (not counting the one in flight).
  int get length => _waiting.length;

  /// Queue [frame]. Completes with true when it was sent, or when a newer frame
  /// of the same type took its place; false when sending failed or the queue
  /// was cleared.
  Future<bool> add(Uint8List frame) {
    // [0xAA][0x55][type]... — see map_protocol.dart
    final type = frame.length > 2 ? frame[2] : -1;
    final item = _Waiting(frame);
    final old = _waiting[type];
    _waiting[type] = item;
    old?.done.complete(true);
    if (!_busy) unawaited(_drain());
    return item.done.future;
  }

  /// Queue [frame] behind the other bulk frames, or [first] of them. False when
  /// it was dropped.
  Future<bool> addBulk(Uint8List frame, {bool first = false}) {
    final item = _Waiting(frame);
    first ? _bulk.addFirst(item) : _bulk.add(item);
    if (!_busy) unawaited(_drain());
    return item.done.future;
  }

  void clearBulk() {
    final items = _bulk.toList();
    _bulk.clear();
    for (final w in items) {
      w.done.complete(false);
    }
  }

  _Waiting _next() {
    if (_bulk.isNotEmpty && (_waiting.isEmpty || _bulkTurns < 4)) {
      _bulkTurns++;
      return _bulk.removeFirst();
    }
    _bulkTurns = 0;
    return _waiting.remove(_waiting.keys.first)!;
  }

  /// Forget everything that waits (link lost / closed).
  void clear() {
    final items = _waiting.values.toList();
    _waiting.clear();
    clearBulk();
    for (final w in items) {
      w.done.complete(false);
    }
  }

  Future<void> _drain() async {
    _busy = true;
    while (_waiting.isNotEmpty || _bulk.isNotEmpty) {
      final item = _next();
      var ok = false;
      try {
        ok = await _send(item.frame);
      } catch (_) {}
      item.done.complete(ok);
    }
    _busy = false;
  }
}
