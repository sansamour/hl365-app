import 'package:flutter_test/flutter_test.dart';
import 'package:navbridge/core/map_protocol.dart';
import 'package:navbridge/core/nav_protocol.dart';
import 'package:navbridge/services/pip_service.dart';

/// What the iPhone floating window is told to draw.
void main() {
  test('on a trip: turn, street, what is left and the nearest camera', () {
    final d = floatingWindowData(
      speedKmh: 57.6,
      limit: 50,
      cameraMeters: const [480, 120],
      iconCode: iconTurnLeft,
      turnMeters: 418,
      street: 'Phan Bội Châu',
      remainingMeters: 8100,
      etaHour: 9,
      etaMinute: 5,
    );
    expect(d, {
      'kmh': 58,
      'limit': 50,
      'camera': '120 m',
      'maneuver': mapManeuverLeft,
      'distance': '418 m',
      'street': 'Phan Bội Châu',
      'remaining': '8,1 km',
      'arrival': 'đến 09:05',
    });
  });

  test('no trip: speed only, nothing left over from a turn', () {
    final d = floatingWindowData(speedKmh: double.nan);
    expect(d, {'kmh': null, 'limit': null, 'camera': null});
  });
}
