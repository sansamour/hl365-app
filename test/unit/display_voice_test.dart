import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:navbridge/core/latest_frame_queue.dart';
import 'package:navbridge/core/settings.dart' show voiceOutput;
import 'package:navbridge/core/voice_frames.dart';
import 'package:navbridge/services/display_voice.dart';

Int16List _tone(int rate, double hz, double seconds, {int silence = 0}) {
  final n = (rate * seconds).round();
  return Int16List.fromList([
    ...List.filled(silence, 0),
    for (var i = 0; i < n; i++)
      (9000 * math.sin(2 * math.pi * hz * i / rate)).round(),
    ...List.filled(silence, 0),
  ]);
}

Uint8List encodePlain(Int16List pcm, int rate) =>
    imaEncode(prepareVoice(pcm, rate));

/// The board: keeps what it is sent, answers like hl365_phonevoice.c.
class _Board implements VoiceLink {
  final Map<int, Uint8List> card = {};
  final List<String> log = [];
  int? _id;
  bool _play = false;
  Uint8List _in = Uint8List(0);
  int _got = 0;
  List<int>? _reply;
  Future<void> _last = Future<void>.value();
  bool muted = false;
  Duration delay = Duration.zero;

  @override
  bool canSpeak = true;
  @override
  int voiceFrameSize = 182;
  @override
  void dropVoice() => log.add('drop');
  @override
  Future<List<int>?> readReply() async => _reply;
  @override
  Future<void> fastLink(bool on) async {}

  void _answer(int cmd, int status, int id, int bytes) {
    final d = ByteData(12)
      ..setUint8(0, 0x56)
      ..setUint8(1, 0x31)
      ..setUint8(2, cmd)
      ..setUint8(3, status)
      ..setUint32(4, id, Endian.little)
      ..setUint32(8, bytes * 2, Endian.little);
    _reply = d.buffer.asUint8List();
  }

  @override
  Future<bool> sendVoice(Uint8List f, {bool first = false}) async {
    // one after the other, like the real queue
    final before = _last;
    final done = Completer<void>();
    _last = done.future;
    await before;
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    done.complete();
    expect(f.length, lessThanOrEqualTo(voiceFrameSize));
    expect(f[3] | f[4] << 8, f.length - 5);
    final p = ByteData.sublistView(f, 5);
    if (f[2] == mapTypeVoiceData) {
      expect(p.getUint32(0, Endian.little), _got);
      _in.setRange(_got, _got + f.length - 9, f, 9);
      _got += f.length - 9;
      if (_got == _in.length) {
        card[_id!] = _in;
        log.add(_play ? 'spoke' : 'kept');
      }
      return true;
    }
    final cmd = p.getUint8(0);
    switch (cmd) {
      case voiceCmdPlay || voiceCmdHas:
        final id = p.getUint32(1, Endian.little);
        final have = card[id];
        _answer(cmd, have == null ? 0 : (muted ? 2 : 1), id, have?.length ?? 0);
        log.add('${cmd == voiceCmdPlay ? 'play' : 'has'}:${have != null}');
      case voiceCmdBegin:
        _id = p.getUint32(1, Endian.little);
        _in = Uint8List(p.getUint32(5, Endian.little));
        expect(p.getUint16(9, Endian.little), voiceRate);
        _play = p.getUint8(11) & 1 == 1;
        expect(p.getUint16(16, Endian.little), lessThanOrEqualTo(_in.length));
        expect(p.getUint32(12, Endian.little), greaterThan(0));
        _got = 0;
        _answer(cmd, 1, _id!, _in.length);
      case voiceCmdStop:
        log.add('stop');
      case voiceCmdMode:
        log.add('mode:${p.getUint8(1)}');
    }
    return true;
  }
}

void main() {
  tearDown(() => voiceOutput = 'phone');

  test('sound survives resampling and ADPCM, silence is cut off', () {
    const rate = 24000;
    final sent = encodePlain(_tone(rate, 440, 0.5, silence: rate), rate);
    final back = imaDecode(sent);
    // half a second plus the 80 ms margins, not 2.5 s
    expect(back.length / voiceRate, closeTo(0.58, 0.02));
    var crossings = 0;
    final from = voiceRate ~/ 10, to = voiceRate * 4 ~/ 10;
    var peak = 0;
    for (var i = from; i < to; i++) {
      if (back[i - 1] < 0 && back[i] >= 0) crossings++;
      peak = math.max(peak, back[i].abs());
    }
    expect(crossings, closeTo(440 * 0.3, 2));
    expect(peak, inInclusiveRange(26000, 31500)); // brought to full loudness
  });

  test('a tone the lower rate cannot carry is removed, not folded back', () {
    final low = imaDecode(encodePlain(_tone(44100, 1000, 0.3), 44100));
    final mix = Int16List.fromList([
      for (final (i, v) in _tone(44100, 1000, 0.3).indexed)
        v + (6000 * math.sin(2 * math.pi * 11000 * i / 44100)).round(),
    ]);
    final cleaned = imaDecode(encodePlain(mix, 44100));
    double rms(Int16List x) =>
        math.sqrt(x.fold<double>(0, (a, v) => a + v * v) / x.length);
    expect(rms(cleaned) / rms(low), closeTo(1, 0.12));
  });

  test('spoken distances are round', () {
    expect(
      roundSpokenMeters('Đi trên Quốc lộ 1, sau 397 mét, rẽ trái vào Phố 38.'),
      'Đi trên Quốc lộ 1, sau 400 mét, rẽ trái vào Phố 38.',
    );
    expect(roundSpokenMeters('Camera phía trước 581 mét'), contains('600 mét'));
    expect(roundSpokenMeters('phía trước 43 mét'), 'phía trước 40 mét');
    expect(roundSpokenMeters('phía trước 3 mét'), 'phía trước 10 mét');
    expect(roundSpokenMeters('còn 1,2 km'), 'còn 1,2 km');
  });

  test('only silence: nothing to send', () {
    expect(encodePlain(Int16List(24000), 24000), isEmpty);
  });

  test('sent once, then played from the card', () async {
    final board = _Board();
    final v = DisplayVoice()..link = board;
    voiceOutput = 'display';
    var made = 0;
    Future<RawSpeech?> make() async {
      made++;
      return RawSpeech(_tone(22050, 300, 0.2), 22050);
    }

    await (await v.say('tts|rẽ trái vào Phan Bội Châu', make))!.done;
    expect(board.log, ['play:false', 'drop', 'spoke']);
    board.log.clear();
    final again = Stopwatch()..start();
    await (await v.say('tts|rẽ trái vào Phan Bội Châu', make))!.done;
    expect(board.log, ['play:true']);
    expect(made, 1);
    // waits for the sentence, so the next one does not talk over it
    expect(again.elapsedMilliseconds, greaterThan(200));
  });

  test('a link slower than speech: collect first, just enough', () {
    // 4 s of Opus at 2200 B/s
    final s = VoiceSound(Uint8List(8800), 64000, opus: true);
    expect(s.startBytes(20000), 1100); // fast: half a second
    expect(s.startBytes(2000), inInclusiveRange(1500, 2300));
    // whatever starts then never runs dry
    for (final rate in [500.0, 1000.0, 2000.0, 2500.0]) {
      final start = s.startBytes(rate);
      expect((8800 - start) / rate, lessThanOrEqualTo(4.0));
    }
  });

  test(
    'hopelessly slow link: the phone speaks, the display gets it later',
    () async {
      final board = _Board()..delay = const Duration(milliseconds: 12);
      final v = DisplayVoice()..link = board;
      voiceOutput = 'display';
      Future<RawSpeech?> make() async =>
          RawSpeech(_tone(16000, 300, 1.2), 16000);
      // the first one measures the link: 182 B per 12 ms and more
      await (await v.say('one', make))!.done;
      board.delay = const Duration(milliseconds: 150);
      await (await v.say('two', make))?.done;
      expect(await v.say('three', make), isNull);
    },
  );

  test(
    'made ahead: played from the card, the making is not waited for',
    () async {
      final board = _Board();
      final v = DisplayVoice()..link = board;
      voiceOutput = 'display';
      var made = 0;
      Future<RawSpeech?> slow() async {
        made++;
        await Future<void>.delayed(const Duration(seconds: 2));
        return RawSpeech(_tone(16000, 300, 0.2), 16000);
      }

      // too slow to make: the phone speaks, and soon
      final t = Stopwatch()..start();
      expect(
        await v.say('turn', slow, expect: const Duration(seconds: 2)),
        isNull,
      );
      expect(t.elapsedMilliseconds, lessThan(300));
      expect(made, 0);
      v.quiet();
      v.prepare({'turn': slow, 'next': slow});
      await Future<void>.delayed(const Duration(seconds: 5));
      expect(made, 2); // 'turn' was asked for twice, made once
      board.log.clear();
      await (await v.say('turn', slow))!.done;
      await (await v.say('next', slow))!.done;
      expect(board.log.where((l) => l != 'drop'), ['play:true', 'play:true']);
      expect(made, 2);
    },
  );

  test('what must be said now does not wait for work done ahead', () async {
    final board = _Board();
    final v = DisplayVoice()..link = board;
    voiceOutput = 'display';
    Future<RawSpeech?> quick() async =>
        RawSpeech(_tone(16000, 300, 0.2), 16000);
    await (await v.say('known', quick))!.done;
    v.quiet();
    var tries = 0;
    v.prepare({
      'later': () async {
        tries++;
        await Future<void>.delayed(const Duration(seconds: 2));
        return quick();
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(tries, 1);
    final t = Stopwatch()..start();
    final s = await v.say('known', quick);
    expect(t.elapsedMilliseconds, lessThan(200));
    await s!.done;
    v.quiet();
    // not disturbed by it: made once, and it arrives
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    expect(tries, 1);
    expect(board.log, contains('kept'));
    expect(board.log.where((l) => l == 'drop').length, 1); // 'known', at first
    board.log.clear();
    await (await v.say('later', quick))!.done;
    expect(board.log, ['play:true']);
  });

  test('never waits long for a sentence that does not get ready', () async {
    final board = _Board();
    var cut = 0;
    final v = DisplayVoice()
      ..link = board
      ..cancelMake = () => cut++;
    voiceOutput = 'display';
    final t = Stopwatch()..start();
    final never = Completer<RawSpeech?>();
    expect(await v.say('x', () => never.future), isNull);
    expect(t.elapsedMilliseconds, inInclusiveRange(1400, 1900));
    expect(cut, greaterThan(0));
    voiceOutput = 'phone'; // ends the background work
    never.complete(null);
  });

  test('stop ends the wait at once', () async {
    final board = _Board();
    final v = DisplayVoice()..link = board;
    voiceOutput = 'display';
    final s = (await v.say(
      'long',
      () async => RawSpeech(_tone(16000, 300, 1.5), 16000),
    ))!;
    final t = Stopwatch()..start();
    v.stop();
    await s.done;
    expect(t.elapsedMilliseconds, lessThan(500));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(board.log.last, 'stop');
  });

  test('the phone speaks when chosen, or when the display cannot', () async {
    final board = _Board();
    final v = DisplayVoice()..link = board;
    Future<RawSpeech?> make() async => null;
    expect(await v.say('a', make), isNull); // voiceOutput = phone
    voiceOutput = 'display';
    expect(await v.say('a', make), isNull); // no sound could be made
    board.canSpeak = false;
    expect(await v.say('a', make), isNull); // old firmware
  });

  test('bulk frames keep their order and leave room for the map', () async {
    final sent = <int>[];
    final q = LatestFrameQueue((f) async {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      sent.add(f[2] == 12 ? f[5] : -f[2]);
      return true;
    });
    final bulk = [
      for (var i = 0; i < 12; i++)
        q.addBulk(Uint8List.fromList([0xAA, 0x55, 12, 1, 0, i])),
    ];
    final map = [
      for (final t in [2, 3])
        q.add(Uint8List.fromList([0xAA, 0x55, t, 1, 0, 0])),
    ];
    expect(await Future.wait([...bulk, ...map]), everyElement(isTrue));
    expect(sent.where((v) => v >= 0), List.generate(12, (i) => i));
    expect(sent.indexOf(-2), lessThanOrEqualTo(5));
    expect(sent.indexOf(-3), lessThanOrEqualTo(10));
  });

  test('dropped bulk frames say so', () async {
    final gate = Completer<bool>();
    final q = LatestFrameQueue((f) => gate.future);
    final first = q.addBulk(Uint8List.fromList([0xAA, 0x55, 12, 0, 0]));
    final second = q.addBulk(Uint8List.fromList([0xAA, 0x55, 12, 0, 0]));
    q.clearBulk();
    expect(await second, isFalse);
    gate.complete(true);
    expect(await first, isTrue);
  });
}
