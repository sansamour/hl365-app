/// Spoken guidance on the HL365 display: the frames that carry it and the sound
/// format. Board side: `hl365_phonevoice.h`.
///
/// Every sentence has an id. The board is asked to play the id; only when its
/// card does not have it yet is the sound sent. It plays while it arrives and is
/// kept for the next time.
///
/// 16 kHz mono, Opus from the phone's own encoder (~2.2 KB per second of speech:
/// a phone without long BLE packets moves only ~2 KB/s, measured on a Masstel
/// Tab 8A). ADPCM (8 KB/s) where there is no encoder.
library;

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

const int mapTypeVoiceCtl = 0x0B;
const int mapTypeVoiceData = 0x0C;

const int voiceCmdPlay = 1;
const int voiceCmdBegin = 2;
const int voiceCmdStop = 3;
const int voiceCmdHas = 4;
const int voiceCmdMode = 5;

/// Sample rate of everything sent to the board.
const int voiceRate = 16000;

Uint8List _frame(int type, Uint8List payload) => Uint8List(5 + payload.length)
  ..[0] = 0xAA
  ..[1] = 0x55
  ..[2] = type
  ..[3] = payload.length & 0xFF
  ..[4] = payload.length >> 8
  ..setAll(5, payload);

Uint8List buildVoiceAsk(int cmd, int id) {
  final p = ByteData(5)
    ..setUint8(0, cmd)
    ..setUint32(1, id, Endian.little);
  return _frame(mapTypeVoiceCtl, p.buffer.asUint8List());
}

/// One sentence, ready to be sent.
class VoiceSound {
  const VoiceSound(this.bytes, this.samples, {required this.opus});
  final Uint8List bytes;
  final int samples;
  final bool opus;

  Duration get length => Duration(milliseconds: samples * 1000 ~/ voiceRate);

  /// Bytes the board must have in hand before it starts, so that the rest
  /// arrives in time over a link of [rate] bytes per second.
  int startBytes(double rate) {
    final perSecond = bytes.length * voiceRate / samples;
    final least = 0.5 * perSecond;
    final short = bytes.length * (1 - rate / (perSecond * 1.15));
    return math.min(bytes.length, math.max(least, short).round());
  }
}

Uint8List buildVoiceBegin(
  int id,
  VoiceSound sound, {
  required bool play,
  int start = 0,
}) {
  final p = ByteData(18)
    ..setUint8(0, voiceCmdBegin)
    ..setUint32(1, id, Endian.little)
    ..setUint32(5, sound.bytes.length, Endian.little)
    ..setUint16(9, voiceRate, Endian.little)
    ..setUint8(11, (play ? 1 : 0) | (sound.opus ? 2 : 0))
    ..setUint32(12, sound.samples, Endian.little)
    ..setUint16(16, math.min(start, 0xFFFF), Endian.little);
  return _frame(mapTypeVoiceCtl, p.buffer.asUint8List());
}

Uint8List buildVoiceStop() =>
    _frame(mapTypeVoiceCtl, Uint8List.fromList([voiceCmdStop]));

Uint8List buildVoiceMode(bool on) =>
    _frame(mapTypeVoiceCtl, Uint8List.fromList([voiceCmdMode, on ? 1 : 0]));

/// [sound] cut into frames of at most [maxFrame] bytes, one BLE write each.
List<Uint8List> buildVoiceData(Uint8List sound, int maxFrame) {
  final room = math.max(16, maxFrame - 9);
  return [
    for (var at = 0; at < sound.length; at += room)
      () {
        final n = math.min(room, sound.length - at);
        final p = Uint8List(4 + n);
        ByteData.sublistView(p).setUint32(0, at, Endian.little);
        p.setRange(4, 4 + n, sound, at);
        return _frame(mapTypeVoiceData, p);
      }(),
  ];
}

/// The part of the display link the voice needs (faked in tests).
abstract class VoiceLink {
  bool get canSpeak;

  /// Largest frame that fits one BLE write.
  int get voiceFrameSize;

  /// [first] = before the sound that still waits to be sent.
  Future<bool> sendVoice(Uint8List frame, {bool first = false});
  void dropVoice();
  Future<List<int>?> readReply();

  /// Sound needs a quick connection; the default one is made to save power.
  Future<void> fastLink(bool on);
}

/// The board's answer to the last question.
class VoiceReply {
  const VoiceReply(this.cmd, this.status, this.id, this.samples);
  final int cmd;

  /// 0 = not on the card, 1 = yes / playing, 2 = sound switched off there.
  final int status;
  final int id;
  final int samples;

  Duration get length => Duration(milliseconds: samples * 1000 ~/ voiceRate);

  static VoiceReply? parse(List<int> v) {
    if (v.length < 12 || v[0] != 0x56 || v[1] != 0x31) return null;
    final d = ByteData.sublistView(Uint8List.fromList(v));
    return VoiceReply(
      v[2],
      v[3],
      d.getUint32(4, Endian.little),
      d.getUint32(8, Endian.little),
    );
  }
}

/// Distances said by the display are round ("Camera phía trước 600 mét", not
/// 581), so that a sentence comes back and can be played from the card.
String roundSpokenMeters(String text) =>
    text.replaceAllMapped(RegExp(r'(\d+) mét'), (m) {
      final v = int.parse(m[1]!);
      final step = v < 100 ? 10 : 50;
      return '${math.max(step, (v / step).round() * step)} mét';
    });

/// 32-bit FNV-1a of [key] — the sentence id.
int voiceId(String key) {
  var h = 0x811C9DC5;
  for (final b in utf8.encode(key)) {
    h ^= b;
    // h * 16777619 without leaving 53-bit integers (web)
    h = (h * 0x193 + ((h & 0xFF) << 24)) & 0xFFFFFFFF;
  }
  return h;
}

/// Mono 16-bit sound at any rate → what is encoded: silence cut off at both
/// ends, brought to a common loudness, 16 kHz. Empty when there is no sound.
Int16List prepareVoice(Int16List pcm, int rate) {
  const quiet = 260;
  var a = 0, b = pcm.length;
  while (a < b && pcm[a].abs() < quiet) {
    a++;
  }
  while (b > a && pcm[b - 1].abs() < quiet) {
    b--;
  }
  if (b - a < rate ~/ 50) return Int16List(0);
  a = math.max(0, a - rate ~/ 50); // 20 ms before, 60 ms after
  b = math.min(pcm.length, b + rate * 3 ~/ 50);
  final x = _resample(Int16List.sublistView(pcm, a, b), rate, voiceRate);
  var peak = 1.0;
  for (final v in x) {
    peak = math.max(peak, v.abs());
  }
  final gain = math.min(4.0, 29000 / peak);
  return Int16List.fromList([for (final v in x) (v * gain).round()]);
}

/// Windowed-sinc resampling (the low-pass sits under the lower rate).
Float64List _resample(Int16List x, int from, int to) {
  if (from == to) {
    return Float64List.fromList([for (final v in x) v.toDouble()]);
  }
  final n = x.length * to ~/ from;
  final cut = math.min(1.0, to / from) * 0.94;
  final half = (10 / cut).ceil();
  final out = Float64List(n);
  for (var i = 0; i < n; i++) {
    final t = i * from / to;
    final c = t.floor();
    var sum = 0.0, w = 0.0;
    for (var k = c - half + 1; k <= c + half; k++) {
      final d = t - k;
      final s = d == 0
          ? 1.0
          : math.sin(math.pi * d * cut) / (math.pi * d * cut);
      final g = s * (0.5 + 0.5 * math.cos(math.pi * d / (half + 1)));
      w += g;
      if (k >= 0 && k < x.length) sum += g * x[k];
    }
    out[i] = sum / w;
  }
  return out;
}

const List<int> _imaStep = [
  7,
  8,
  9,
  10,
  11,
  12,
  13,
  14,
  16,
  17,
  19,
  21,
  23,
  25,
  28,
  31,
  34,
  37,
  41,
  45, //
  50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230,
  253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963,
  1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327,
  3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442,
  11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794,
  32767,
];
const List<int> _imaIndex = [-1, -1, -1, -1, 2, 4, 6, 8];

class _Ima {
  int pred = 0, idx = 0;

  int decode(int nib) {
    final st = _imaStep[idx];
    var d = st >> 3;
    if (nib & 1 != 0) d += st >> 2;
    if (nib & 2 != 0) d += st >> 1;
    if (nib & 4 != 0) d += st;
    pred = (pred + (nib & 8 != 0 ? -d : d)).clamp(-32768, 32767);
    idx = (idx + _imaIndex[nib & 7]).clamp(0, 88);
    return pred;
  }

  int encode(int v) {
    var st = _imaStep[idx], d = v - pred, nib = 0;
    if (d < 0) {
      nib = 8;
      d = -d;
    }
    if (d >= st) {
      nib |= 4;
      d -= st;
    }
    st >>= 1;
    if (d >= st) {
      nib |= 2;
      d -= st;
    }
    st >>= 1;
    if (d >= st) nib |= 1;
    decode(nib);
    return nib;
  }
}

/// IMA ADPCM, low nibble first, starting from silence.
Uint8List imaEncode(List<int> pcm) {
  final s = _Ima();
  final out = Uint8List((pcm.length + 1) ~/ 2);
  for (var i = 0; i < pcm.length; i++) {
    final n = s.encode(pcm[i]);
    out[i >> 1] |= i.isEven ? n : n << 4;
  }
  return out;
}

Int16List imaDecode(Uint8List data) {
  final s = _Ima();
  final out = Int16List(data.length * 2);
  for (var i = 0; i < data.length; i++) {
    out[i * 2] = s.decode(data[i] & 15);
    out[i * 2 + 1] = s.decode(data[i] >> 4);
  }
  return out;
}
