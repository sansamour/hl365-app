/// BLE client for the **ESP32 2.8" navigation display** (ESP32_OSM_NAV
/// "NAV-OSM" board) — a parallel client to [BleClock].
///
/// Unlike the DA14585 E-ink clock this board needs no MAC-registration / key
/// handshake: it's a pure receiver. Connect, optionally read the "ready"
/// banner, then stream compact binary overlay frames ([map_protocol.dart])
/// — route / pos / nav / eta / clock — on nav updates.
///
/// The board advertises continuously (NimBLE), so a normal name/service scan
/// finds it reliably; no periodic-advertising wake-up dance needed.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:navbridge/core/latest_frame_queue.dart';
import 'package:navbridge/core/map_protocol.dart'
    show buildMapRouteFrame, mapTypeWeather;
import 'package:navbridge/core/voice_frames.dart' show VoiceLink;

/// Link state exposed to the UI (decoupled from flutter_blue_plus types).
enum ClockLink { off, connecting, connected }

/// One BLE device seen during the picker scan.
class ScannedClockDevice {
  final String id; // remoteId (MAC on Android)
  final String name;
  final int rssi;

  const ScannedClockDevice({
    required this.id,
    required this.name,
    required this.rssi,
  });
}

/// GATT profile of the ESP32 nav display (`ble_nav.cpp`).
abstract final class MapDisplayGatt {
  static const String serviceUuid = '5a7e1000-2b2f-4f66-9f9a-5c0f8e1a2b3c';
  static const String writeCharUuid = '5a7e1001-2b2f-4f66-9f9a-5c0f8e1a2b3c';

  /// Second service: weather (phone -> ESP), same binary framing.
  static const String weatherServiceUuid =
      '5a7e2000-2b2f-4f66-9f9a-5c0f8e1a2b3c';
  static const String weatherCharUuid = '5a7e2001-2b2f-4f66-9f9a-5c0f8e1a2b3c';

  /// Advertise names we accept (board = "NAV-OSM"; future boards may say
  /// "NAVMAP-ESP32").
  static const List<String> acceptedNames = ['NAV-OSM', 'NAVMAP'];
}

class BleMapClock implements VoiceLink {
  BluetoothDevice? _device;
  BluetoothCharacteristic? _write;
  BluetoothCharacteristic? _weatherWrite;
  final _linkController = StreamController<ClockLink>.broadcast();
  final _scanController =
      StreamController<List<ScannedClockDevice>>.broadcast();
  final _gpsController = StreamController<String>.broadcast();
  final _gpsFrameController = StreamController<Uint8List>.broadcast();
  StreamSubscription<List<int>>? _notifySub;
  final Map<String, ScannedClockDevice> _devices = {};
  ClockLink _link = ClockLink.off;
  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  bool _scanActive = false;

  /// "NAV-OSM ready" banner read from the char on connect ('' if unavailable).
  String hello = '';

  ClockLink get link => _link;
  bool get isConnected => _link == ClockLink.connected && _write != null;
  bool get isScanning => _scanActive;

  /// Stream of link state changes for the UI.
  Stream<ClockLink> get linkStream => _linkController.stream;

  /// Live list of BLE devices seen while the picker scan is running.
  Stream<List<ScannedClockDevice>> get deviceStream => _scanController.stream;

  /// Raw NMEA lines broadcast by the ESP GPS (when enabled + a fix exists).
  Stream<String> get gpsNmeaStream => _gpsController.stream;

  /// Compact AA55 binary GPS frames (type 0x0A) from the ESP bridge — the
  /// board's current protocol (`gps_read_frame`).
  Stream<Uint8List> get gpsFrameStream => _gpsFrameController.stream;

  BluetoothDevice? get device => _device;

  void _setLink(ClockLink l) {
    _link = l;
    // The controller is closed in [dispose]; a connection event that lands after
    // that must not throw "Bad state: Cannot add event after closing".
    if (!_linkController.isClosed) _linkController.add(l);
  }

  Future<void> _ensureAdapterOn() async {
    final state = await FlutterBluePlus.adapterState.first;
    if (state == BluetoothAdapterState.on) return;
    debugPrint('[MAP] adapter is $state — turning on...');
    try {
      await FlutterBluePlus.turnOn();
      await FlutterBluePlus.adapterState
          .firstWhere((s) => s == BluetoothAdapterState.on)
          .timeout(const Duration(seconds: 10));
      debugPrint('[MAP] adapter is on');
    } catch (e) {
      debugPrint('[MAP] failed to turn on adapter: $e');
    }
  }

  /// Start a continuous scan, streaming the accumulated device list.
  Future<void> startScan() async {
    if (_scanActive) return;
    _scanActive = true;
    await _ensureAdapterOn();
    _scanSub = FlutterBluePlus.scanResults.listen((results) {
      for (final r in results) {
        final d = r.device;
        final mac = d.remoteId.str;
        final name = d.platformName.isNotEmpty
            ? d.platformName
            : r.advertisementData.advName;
        _devices[mac] = ScannedClockDevice(id: mac, name: name, rssi: r.rssi);
      }
      if (!_scanController.isClosed) {
        _scanController.add(_devices.values.toList());
      }
    });
    unawaited(FlutterBluePlus.startScan());
  }

  Future<void> stopScan() async {
    _scanActive = false;
    await _scanSub?.cancel();
    _scanSub = null;
    if (FlutterBluePlus.isScanningNow) {
      await FlutterBluePlus.stopScan();
    }
  }

  /// Connect to the map display. When `mac` is given (e.g. picked from a
  /// scan) connect straight to it; otherwise auto-hunt for a device
  /// advertising the NAV-OSM service or name.
  Future<void> connect({String? mac}) async {
    await disconnect();
    await stopScan();
    await _ensureAdapterOn();
    _setLink(ClockLink.connecting);
    try {
      BluetoothDevice? device;
      if (mac != null && mac.isNotEmpty) {
        debugPrint('[MAP] connecting to picked device $mac');
        device = BluetoothDevice(remoteId: DeviceIdentifier(mac));
        await _clearGattCache(device);
        await device
            .connect(timeout: const Duration(seconds: 20))
            .timeout(const Duration(seconds: 25));
      } else {
        device = await _scanForMap();
        if (device == null) {
          throw Exception(
            'Không tìm thấy màn hình ESP32 — hãy bật nguồn màn hình rồi thử lại.',
          );
        }
        // discoverServices() throws when not connected — connect the scanned
        // device explicitly (same as the by-MAC path).
        debugPrint('[MAP] connecting to scanned device ${device.remoteId.str}');
        await _clearGattCache(device);
        await device
            .connect(timeout: const Duration(seconds: 20))
            .timeout(const Duration(seconds: 25));
      }
      _device = device;
      if (defaultTargetPlatform == TargetPlatform.android) {
        try {
          await _device!.requestMtu(512);
        } catch (e) {
          debugPrint('[MAP] requestMtu failed: $e');
        }
      }

      await _device!.discoverServices();
      await _findCharacteristic();
      if (_write == null) {
        throw Exception(
          'Không tìm thấy Write characteristic (${MapDisplayGatt.serviceUuid})',
        );
      }
      await _readHello();
      _setLink(ClockLink.connected);
      _watchConnection(_device);
    } catch (e) {
      _setLink(ClockLink.off);
      rethrow;
    }
  }

  /// Watch [BluetoothDevice.connectionState] so an unexpected hardware drop
  /// (power-off / out-of-range / drained battery) sets link off, which lets
  /// [BleAutoConnectService] schedule a reconnect. Manual disconnects are
  /// handled by [disconnect].
  void _watchConnection(BluetoothDevice? device) {
    _connSub?.cancel();
    if (device == null) return;
    _connSub = device.connectionState.listen((state) {
      if (state == BluetoothConnectionState.disconnected) {
        debugPrint('[MAP] link dropped by hardware (${device.remoteId.str})');
        _queue.clear();
        _setLink(ClockLink.off);
      }
    });
  }

  /// Auto-hunt the map display: it advertises continuously, so a short scan
  /// by service UUID / accepted name suffices.
  Future<BluetoothDevice?> _scanForMap({int maxAttempts = 3}) async {
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final found = Completer<BluetoothDevice?>();
      final seen = <String>{};
      final sub = FlutterBluePlus.scanResults.listen((results) {
        for (final r in results) {
          final d = r.device;
          final mac = d.remoteId.str.toUpperCase();
          if (seen.add(mac)) {
            final name =
                (d.platformName.isNotEmpty
                        ? d.platformName
                        : r.advertisementData.advName)
                    .toUpperCase();
            final hasService = r.advertisementData.serviceUuids.any(
              (u) =>
                  u.str128.toLowerCase() ==
                  MapDisplayGatt.serviceUuid.toLowerCase(),
            );
            final accepted = MapDisplayGatt.acceptedNames.any(
              (n) => name.isNotEmpty && name.contains(n.toUpperCase()),
            );
            debugPrint(
              '[MAP] scan: $mac name="$name" rssi=${r.rssi} svc=$hasService',
            );
            if (hasService || accepted) {
              if (!found.isCompleted) found.complete(d);
            }
          }
        }
      });
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
      final device = await found.future.timeout(
        const Duration(seconds: 11),
        onTimeout: () => null,
      );
      await sub.cancel();
      if (FlutterBluePlus.isScanningNow) {
        await FlutterBluePlus.stopScan();
      }
      if (device != null) {
        debugPrint(
          '[MAP] found display on attempt ${attempt + 1}: ${device.remoteId.str}',
        );
        return device;
      }
      debugPrint(
        '[MAP] scan attempt ${attempt + 1}/$maxAttempts: not found, retrying...',
      );
    }
    return null;
  }

  Future<void> _findCharacteristic() async {
    for (final s in _device!.servicesList) {
      final svc = s.uuid.str128.toLowerCase();
      if (svc == MapDisplayGatt.serviceUuid.toLowerCase()) {
        for (final c in s.characteristics) {
          if (c.uuid.str128.toLowerCase() ==
              MapDisplayGatt.writeCharUuid.toLowerCase()) {
            _write = c;
            debugPrint(
              '[MAP] write char props: '
              'write=${c.properties.write} '
              'writeWithoutResponse=${c.properties.writeWithoutResponse} '
              'notify=${c.properties.notify}',
            );
            // Subscribe so the ESP can broadcast GPS to us: the nav char's
            // NOTIFY carries the compact AA55 GPS frame (type 0x0A, current
            // protocol) or raw NMEA lines (legacy).
            if (c.properties.notify) {
              await c.setNotifyValue(true);
              _notifySub?.cancel();
              _notifySub = c.onValueReceived.listen((v) {
                // Current protocol: compact AA55 binary GPS frame.
                if (v.length >= 5 && v[0] == 0xAA && v[1] == 0x55) {
                  _gpsFrameController.add(Uint8List.fromList(v));
                  return;
                }
                // Legacy: raw NMEA text line.
                final s2 = String.fromCharCodes(v).trim();
                if (s2.isNotEmpty && s2.startsWith(r'$')) {
                  _gpsController.add(s2);
                }
              });
              debugPrint('[MAP] subscribed to GPS NMEA notify');
            }
          }
        }
      } else if (svc == MapDisplayGatt.weatherServiceUuid.toLowerCase()) {
        for (final c in s.characteristics) {
          if (c.uuid.str128.toLowerCase() ==
              MapDisplayGatt.weatherCharUuid.toLowerCase()) {
            _weatherWrite = c;
            debugPrint('[MAP] weather write char found');
          }
        }
      }
    }
  }

  /// Send a weather frame to the ESP's weather service (type 0x07). Best-effort:
  /// false when the board has no weather service (use [sendFrame] then).
  Future<bool> sendWeatherFrame(Uint8List frame) async {
    if (_weatherWrite == null) return false;
    return _queue.add(frame);
  }

  /// Read the board's "NAV-OSM ready" banner (best-effort).
  Future<void> _readHello() async {
    final w = _write;
    if (w == null || !w.properties.read) return;
    try {
      final v = await w.read().timeout(const Duration(seconds: 5));
      hello = String.fromCharCodes(v);
      debugPrint('[MAP] hello: "$hello"');
    } catch (e) {
      debugPrint('[MAP] read hello failed: $e');
    }
  }

  /// Queue a binary overlay frame for the board. One frame is written at a
  /// time and a waiting frame is replaced by a newer one of its type, so a slow
  /// link shows fresh data late instead of building a backlog.
  Future<bool> sendFrame(Uint8List frame) async {
    if (_write == null) return false;
    return _queue.add(frame);
  }

  /// Tell the board that no trip runs any more (cancelled or closed): an empty
  /// route. Frames of the old trip still waiting would bring it back — drop them.
  Future<bool> sendTripEnd() async {
    if (_write == null) return false;
    _queue.clear();
    return _queue.add(buildMapRouteFrame(const []));
  }

  // ---- spoken guidance on the display (display_voice.dart) ----

  /// The board's banner says whether it takes sound.
  @override
  bool get canSpeak => isConnected && hello.contains('voice1');

  @override
  int get voiceFrameSize => ((_device?.mtuNow ?? 23) - 3).clamp(20, 500);

  @override
  Future<bool> sendVoice(Uint8List frame, {bool first = false}) async =>
      _write != null && await _queue.addBulk(frame, first: first);

  @override
  void dropVoice() => _queue.clearBulk();

  @override
  Future<void> fastLink(bool on) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _device?.requestConnectionPriority(
        connectionPriorityRequest: on
            ? ConnectionPriority.high
            : ConnectionPriority.balanced,
      );
    } catch (e) {
      debugPrint('[MAP] connection priority: $e');
    }
  }

  @override
  Future<List<int>?> readReply() async {
    try {
      return await _write?.read(timeout: 3);
    } catch (e) {
      debugPrint('[MAP] read reply failed: $e');
      return null;
    }
  }

  late final LatestFrameQueue _queue = LatestFrameQueue(_writeFrame);

  Future<bool> _writeFrame(Uint8List frame) async {
    final weather = _weatherWrite;
    // Both characteristics feed the same parser on HL365, and the weather one
    // takes writes without response: several per connection event instead of one
    // per two. A board that speaks (`voice1`) gets everything there.
    if (weather != null &&
        frame.length > 2 &&
        (frame[2] == mapTypeWeather || canSpeak) &&
        await _writeTo(weather, frame)) {
      return true;
    }
    final w = _write;
    return w != null && await _writeTo(w, frame);
  }

  /// Write [frame] in pieces that fit the MTU, with the write type the
  /// characteristic supports. The MTU is what the board agreed to, not the 512
  /// we asked for: HL365 answers 256, and the fixed 500-byte pieces used before
  /// made every 268-byte whole-route frame fail.
  Future<bool> _writeTo(BluetoothCharacteristic c, Uint8List frame) async {
    final chunkSize = (c.device.mtuNow - 3).clamp(20, 500);
    // Only write types the board declares: asking for the other one throws.
    final types = [
      if (c.properties.writeWithoutResponse) true,
      if (c.properties.write) false,
    ];
    for (var i = 0; i < frame.length; i += chunkSize) {
      final end = i + chunkSize > frame.length ? frame.length : i + chunkSize;
      final chunk = Uint8List.sublistView(frame, i, end);
      var ok = false;
      for (final noResponse in types) {
        try {
          // The library's own timeout, not Future.timeout(): that one gives up
          // waiting but leaves the write in the library's queue.
          await c.write(chunk, withoutResponse: noResponse, timeout: 5);
          ok = true;
          break;
        } catch (e) {
          debugPrint('[MAP] write(response=${!noResponse}) failed: $e');
        }
      }
      if (!ok) return false;
    }
    return true;
  }

  /// Android caches GATT services; after many connect/disconnect cycles the
  /// stale cache makes the next connect fail (Android error 133). Clear it
  /// before (re)connecting. No-op elsewhere.
  Future<void> _clearGattCache(BluetoothDevice d) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await d.clearGattCache();
    } catch (_) {}
  }

  Future<void> disconnect() async {
    _connSub?.cancel();
    _connSub = null;
    _scanSub?.cancel();
    _scanSub = null;
    _notifySub?.cancel();
    _notifySub = null;
    if (FlutterBluePlus.isScanningNow) {
      await FlutterBluePlus.stopScan();
    }
    final dev = _device;
    _queue.clear();
    _write = null;
    _weatherWrite = null;
    _device = null;
    hello = '';
    _setLink(ClockLink.off);
    try {
      await dev?.disconnect();
    } catch (_) {}
  }

  void dispose() {
    // Cancel EVERY subscription that feeds a controller BEFORE closing it.
    // `_connSub` (the hardware-disconnect watcher) calls [_setLink], which adds
    // to `_linkController`; leaving it subscribed across `close()` was the way
    // a post-dispose BLE drop became "Cannot add event after closing".
    _notifySub?.cancel();
    _notifySub = null;
    _connSub?.cancel();
    _connSub = null;
    _scanSub?.cancel();
    _scanSub = null;
    _queue.clear();
    _linkController.close();
    _scanController.close();
    _gpsController.close();
    _gpsFrameController.close();
  }
}
