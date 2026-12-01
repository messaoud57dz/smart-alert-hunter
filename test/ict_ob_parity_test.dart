import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:smart_alert_hunter/ict_ob_algorithm.dart';

void main() {
  test('Dart ICT OB result matches the shared Python parity fixture', () {
    final fixture = jsonDecode(
      File('test/fixtures/ict_ob_parity.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final candles = (fixture['candles'] as List<dynamic>).map((item) {
      final row = item as Map<String, dynamic>;
      return row.map((key, value) => MapEntry(key, (value as num).toDouble()));
    }).toList();

    final result = findBullishObData(
      candles,
      (fixture['currentPrice'] as num).toDouble(),
      swingLookback: fixture['swingLookback'] as int,
    );

    expect(result, isNotNull);
    final expected = fixture['expected'] as Map<String, dynamic>;
    expect((result!['low'] as double), closeTo((expected['low'] as num).toDouble(), 1e-12));
    expect((result['high'] as double), closeTo((expected['high'] as num).toDouble(), 1e-12));
    expect(result['breaker'], expected['breaker']);
  });

  test('price at or below OB top does not produce an active zone', () {
    final fixture = jsonDecode(
      File('test/fixtures/ict_ob_parity.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final candles = (fixture['candles'] as List<dynamic>).map((item) {
      final row = item as Map<String, dynamic>;
      return row.map((key, value) => MapEntry(key, (value as num).toDouble()));
    }).toList();

    expect(
      findBullishObData(candles, 1.0, swingLookback: fixture['swingLookback'] as int),
      isNull,
    );
  });
}
