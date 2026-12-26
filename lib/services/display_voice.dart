/// Speaks the guidance on the HL365 display instead of (or as well as) the
/// phone. Which one: [voiceOutput]. See `core/voice_frames.dart` for the link.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show AssetManifest, rootBundle;

import 'package:navbridge/core/settings.dart' show voiceOutput, voicePack;
import 'package:navbridge/core/voice_frames.dart';
import 'package:navbridge/services/ble_map_clock.dart';

/// Uncompressed mono sound, as the phone made or decoded it.
class RawSpeech {
  const RawSpeech(this.pcm, this.rate);
  final Int16List pcm;
  final int rate;
}

/// A sentence the display is speaking; [done] = it has finished (or was cut).
class DisplaySpeech {
  DisplaySpeech(this.done);
  final Future<void> done;
}

typedef SpeechMaker = Future<RawSpeech?> Function();

Int16List _prepare((Int16List, int) a) => prepareVoice(a.$1, a.$2);
Uint8List _adpcm(Int16List pcm) => imaEncode(pcm);

class DisplayVoice {
  DisplayVoice();

  static final DisplayVoice instance = DisplayVoice();

  /// Decodes a bundled clip; set by [VoiceGuide], which owns the audio channel.
  Future<RawSpeech?> Function(String asset)? _decodeAsset;
  set decodeAsset(Future<RawSpeech?> Function(String asset) f) =>
      _decodeAsset = f;

  /// 16 kHz mono → Opus packets, each after its length (u16); null = this phone
  /// has no encoder. Set by [VoiceGuide].
  Future<Uint8List?> Function(Int16List pcm)? encodeOpus;

  /// What the link moved lately, bytes per second.
  double? _rate;

  /// Speaking later than this is worse than the phone speaking at once.
  static const Duration _tooLate = Duration(milliseconds: 2500);

  VoiceLink? _link;
  StreamSubscription<ClockLink>? _sub;

  /// Grows with every [stop]; work started before it gives up.
  int _epoch = 0;

  /// The background copy ([_fill]) steps aside whenever something is said.
  int _said = 0;
  DateTime _quietUntil = DateTime.fromMillisecondsSinceEpoch(0);
  bool _working = false;

  /// Ends the making of a sentence that is not needed at once.
  void Function()? cancelMake;

  /// Sentence ids known to be on the display's card.
  final Set<int> _onCard = {};

  /// Sentences of the turn ahead, made and sent before they are needed.
  Map<String, SpeechMaker> _ahead = {};

  /// Sentences the phone had to speak: sent for the next time.
  final Map<String, SpeechMaker> _later = {};
  List<String> _clips = const [];
  String _clipsOf = '';

  Future<void> _lock = Future<void>.value();
  Future<void> _sendLock = Future<void>.value();

  /// Made, not on the card yet: an interrupted transfer is not a reason to make
  /// the sentence again.
  final Map<String, VoiceSound> _made = {};

  /// True when guidance is to be spoken on the display and it can do it.
  bool get ready => voiceOutput != 'phone' && (_link?.canSpeak ?? false);

  void attach(BleMapClock clock) {
    unawaited(_sub?.cancel());
    _link = clock;
    _sub = clock.linkStream.listen((l) {
      _rate = null;
      _onCard.clear();
      _clipsOf = '';
      if (l == ClockLink.connected) unawaited(applyOutput());
    });
  }

  @visibleForTesting
  set link(VoiceLink l) => _link = l;

  /// Tell the display whether the phone speaks through it (its own prompts keep
  /// quiet then). After connecting and when the setting changes.
  Future<void> applyOutput() async {
    final link = _link;
    if (link == null || !link.canSpeak) return;
    await link.fastLink(ready);
    await link.sendVoice(buildVoiceMode(ready));
    if (ready) _wake();
  }

  /// One question to the board at a time; it goes before waiting sound.
  Future<VoiceReply?> _askOne(VoiceLink link, Uint8List frame, int id) {
    final c = Completer<void>();
    final before = _lock;
    _lock = c.future;
    return before.then((_) => _ask(link, frame, id)).whenComplete(c.complete);
  }

  /// One sentence on its way at a time.
  Future<T> _sendingOne<T>(Future<T> Function() job) {
    final c = Completer<void>();
    final before = _sendLock;
    _sendLock = c.future;
    return before.then((_) => job()).whenComplete(c.complete);
  }

  /// The way must be free at once: end the work done ahead.
  void _interrupt(VoiceLink link) {
    _said++;
    _quietUntil = DateTime.now().add(const Duration(seconds: 12));
    cancelMake?.call();
    link.dropVoice();
  }

  Future<VoiceReply?> _ask(VoiceLink link, Uint8List frame, int id) async {
    if (!await link.sendVoice(frame, first: true)) return null;
    final v = await link.readReply();
    final r = v == null ? null : VoiceReply.parse(v);
    return r != null && r.id == id ? r : null;
  }

  /// Speak the sentence called [key]; [make] produces its sound when the
  /// display does not have it, which takes about [expect]. Null = not possible
  /// or not in time: the phone speaks now, the display gets it for next time.
  Future<DisplaySpeech?> say(
    String key,
    SpeechMaker make, {
    Duration expect = Duration.zero,
  }) async {
    final link = _link;
    if (link == null || !ready) return null;
    final epoch = _epoch;
    final id = voiceId(key);
    final at = Stopwatch()..start();
    DisplaySpeech? tooSlow(String why) {
      debugPrint('VOICE: display $why after ${at.elapsedMilliseconds} ms');
      _later[key] = make;
      if (_later.length > 20) _later.remove(_later.keys.first);
      _wake();
      return null;
    }

    // What the card has is played without disturbing the work done ahead.
    final have = await _askOne(link, buildVoiceAsk(voiceCmdPlay, id), id);
    if (epoch != _epoch) return null;
    if (have?.status == 2) return DisplaySpeech(Future<void>.value());
    if (have?.status == 1) {
      _onCard.add(id);
      debugPrint(
        'VOICE: display plays "$key" from its card '
        'after ${at.elapsedMilliseconds} ms',
      );
      return DisplaySpeech(_wait(have!.length, epoch));
    }
    _interrupt(link);
    if (have == null) return null;
    var sound = _made[key];
    if (sound == null) {
      if (expect > _patience) return tooSlow('needs $expect to make "$key",');
      // (typed anew: timeout() fails on a Future<RawSpeech> with a null answer)
      final raw = await Future<RawSpeech?>(make).timeout(
        _patience,
        onTimeout: () {
          cancelMake?.call();
          return null;
        },
      );
      if (epoch != _epoch) return null;
      sound = raw == null ? null : await _pack(raw);
      if (epoch != _epoch) return null;
      if (sound == null) return tooSlow('has no sound for "$key"');
      _keep(key, sound);
    }
    final packed = sound;
    final made = at.elapsedMilliseconds;
    final rate = _rate ?? 4000;
    final start = packed.startBytes(rate);
    final fill = Duration(milliseconds: (start * 1000 / rate).round());
    if (at.elapsed + fill > _tooLate) {
      return tooSlow('would need $fill more for "$key",');
    }
    final begun = Completer<bool>();
    final sent = _sendingOne(() async {
      final begin = buildVoiceBegin(id, packed, play: true, start: start);
      final ok =
          epoch == _epoch && (await _askOne(link, begin, id))?.status == 1;
      begun.complete(ok);
      if (!ok || !await _sendSound(link, packed.bytes)) return;
      _onCard.add(id);
      _made.remove(key);
      debugPrint(
        'VOICE: display "$key" ${packed.bytes.length} B '
        '${packed.opus ? 'opus' : 'adpcm'} for ${packed.length.inMilliseconds} '
        'ms, ready after $made ms, starts at $start B, sent after '
        '${at.elapsedMilliseconds} ms, link ${_rate?.round()} B/s',
      );
    });
    if (!await begun.future) return null;
    return DisplaySpeech(
      Future.wait([sent, _wait(packed.length + fill, epoch)]).then((_) {}),
    );
  }

  void _keep(String key, VoiceSound sound) {
    _made[key] = sound;
    if (_made.length > 12) _made.remove(_made.keys.first);
  }

  /// Making a sentence may take this long before the phone speaks instead.
  static const Duration _patience = Duration(milliseconds: 1500);

  /// Nothing is being said (any more): the background work may go on.
  void quiet() => _quietUntil = DateTime.now();

  /// The sentences that will be needed next, the first one soonest. Replaces
  /// what was announced before; what the card already has costs nothing.
  void prepare(Map<String, SpeechMaker> sentences) {
    if (!ready) return;
    _ahead = {
      for (final e in sentences.entries)
        if (!_onCard.contains(voiceId(e.key))) e.key: e.value,
    };
    if (_ahead.isNotEmpty) _wake();
  }

  Future<VoiceSound?> _pack(RawSpeech raw) async {
    final pcm = await compute(_prepare, (raw.pcm, raw.rate));
    if (pcm.isEmpty) return null;
    final opus = await encodeOpus?.call(pcm);
    if (opus != null && opus.isNotEmpty) {
      return VoiceSound(opus, pcm.length, opus: true);
    }
    return VoiceSound(await compute(_adpcm, pcm), pcm.length, opus: false);
  }

  Future<bool> _sendSound(VoiceLink link, Uint8List sound) async {
    final t = Stopwatch()..start();
    final all = await Future.wait([
      for (final f in buildVoiceData(sound, link.voiceFrameSize))
        link.sendVoice(f),
    ]);
    final ok = all.every((ok) => ok);
    if (ok && sound.length > 1500 && t.elapsedMilliseconds > 0) {
      final now = sound.length * 1000 / t.elapsedMilliseconds;
      // Quick to believe that the link got worse, slow to believe it got better.
      _rate = _rate == null
          ? now
          : math.min(_rate! * 0.6 + now * 0.4, now * 1.5);
    }
    return ok;
  }

  /// The length of the sentence plus what the start takes; ends early on [stop].
  Future<void> _wait(Duration length, int epoch) async {
    final end = DateTime.now().add(length + const Duration(milliseconds: 500));
    while (epoch == _epoch && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// Cut what the display is saying.
  void stop() {
    _epoch++;
    final link = _link;
    if (link == null || !link.canSpeak) return;
    link.dropVoice();
    unawaited(link.sendVoice(buildVoiceStop(), first: true));
  }

  static String clipKey(String asset) => 'clip|$asset';

  void _wake() {
    if (_working) return;
    _working = true;
    unawaited(_work().whenComplete(() => _working = false));
  }

  /// While nothing is said, put on the display's card what it will need: first
  /// the sentences of the turn ahead, then those the phone had to speak, then
  /// the clips of the chosen voice pack.
  Future<void> _work() async {
    final failed = <String, int>{};
    while (ready) {
      if (DateTime.now().isBefore(_quietUntil)) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        continue;
      }
      final job = await _nextJob(failed);
      if (job == null) return;
      final (key, make) = job;
      if (!await _copy(key, make)) {
        failed[key] = (failed[key] ?? 0) + 1;
        await Future<void>.delayed(const Duration(milliseconds: 700));
      }
    }
  }

  Future<(String, SpeechMaker)?> _nextJob(Map<String, int> failed) async {
    bool open(String key) =>
        !_onCard.contains(voiceId(key)) && (failed[key] ?? 0) < 5;
    for (final list in [_ahead, _later]) {
      list.removeWhere((key, _) => !open(key));
      if (list.isNotEmpty) return (list.keys.first, list.values.first);
    }
    final decode = _decodeAsset;
    if (decode == null || voicePack.isEmpty) return null;
    if (_clipsOf != voicePack) {
      _clipsOf = voicePack;
      try {
        final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
        _clips = [
          for (final a in manifest.listAssets())
            // '._x.mp3' = macOS leftovers in the pack archive, not sound
            if (a.startsWith('assets/audio/$voicePack/') &&
                a.endsWith('.mp3') &&
                !a.contains('/._'))
              a,
        ];
      } catch (e) {
        _clips = const [];
        debugPrint('VOICE: no clip list: $e');
      }
    }
    for (final a in _clips) {
      if (open(clipKey(a))) return (clipKey(a), () => decode(a));
    }
    return null;
  }

  /// Put the sentence on the card. False = it failed; interrupted by something
  /// that had to be said is not a failure.
  Future<bool> _copy(String key, SpeechMaker make) async {
    final said = _said;
    bool cut() => said != _said || !ready;
    final id = voiceId(key);
    final link = _link;
    if (link == null || cut()) return cut();
    final have = await _askOne(link, buildVoiceAsk(voiceCmdHas, id), id);
    if (have == null) return cut();
    if (have.status != 0) {
      _onCard.add(id);
      return true;
    }
    final at = Stopwatch()..start();
    var sound = _made[key];
    if (sound == null) {
      final raw = await make();
      if (raw == null) return cut();
      sound = await _pack(raw);
      if (sound == null) return false;
      _keep(key, sound);
    }
    if (cut()) return true;
    final packed = sound;
    final made = at.elapsedMilliseconds;
    return _sendingOne(() async {
      if (cut()) return true;
      final begin = buildVoiceBegin(id, packed, play: false);
      if ((await _askOne(link, begin, id))?.status != 1) return cut();
      if (!await _sendSound(link, packed.bytes)) return cut();
      _onCard.add(id);
      _made.remove(key);
      debugPrint(
        'VOICE: display got "$key" in advance (${packed.bytes.length} B, made '
        'in $made ms, sent after ${at.elapsedMilliseconds} ms)',
      );
      return true;
    });
  }
}
