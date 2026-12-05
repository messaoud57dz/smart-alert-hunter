import 'dart:math' as math;

/// Pure ICT Bullish Order Block calculation shared by the scanner and parity tests.
/// Keep the Python port in backend/monitor_v2.py aligned with this function.
Map<String, Object>? findBullishObData(
  List<Map<String, double>> candles,
  double currentPrice, {
  int swingLookback = 10,
}) {
  if (candles.length < swingLookback + 5) return null;

  int os = 0;
  double? swingTop;
  int? swingTopIndex;
  bool swingTopCrossed = false;
  final bullishObs = <_IctObData>[];

  for (int i = 0; i < candles.length; i++) {
    if (i >= swingLookback) {
      final pivotIndex = i - swingLookback;
      final windowStart = i - swingLookback + 1;
      double upper = candles[windowStart]['high']!;
      double lower = candles[windowStart]['low']!;

      for (int j = windowStart + 1; j <= i; j++) {
        upper = math.max(upper, candles[j]['high']!);
        lower = math.min(lower, candles[j]['low']!);
      }

      int newOs = os;
      if (candles[pivotIndex]['high']! > upper) {
        newOs = 0;
      } else if (candles[pivotIndex]['low']! < lower) {
        newOs = 1;
      }

      if (newOs == 0 && os != 0) {
        swingTop = candles[pivotIndex]['high']!;
        swingTopIndex = pivotIndex;
        swingTopCrossed = false;
      }
      os = newOs;
    }

    final candle = candles[i];
    if (swingTop != null &&
        swingTopIndex != null &&
        !swingTopCrossed &&
        candle['close']! > swingTop) {
      swingTopCrossed = true;
      final previousIndex = i - 1;
      double minimumBody = math.min(
        candles[previousIndex]['open']!,
        candles[previousIndex]['close']!,
      );
      double maximumBody = math.max(
        candles[previousIndex]['open']!,
        candles[previousIndex]['close']!,
      );

      for (int j = previousIndex; j > swingTopIndex; j--) {
        final bodyLow = math.min(candles[j]['open']!, candles[j]['close']!);
        final bodyHigh = math.max(candles[j]['open']!, candles[j]['close']!);
        if (bodyLow <= minimumBody) {
          minimumBody = bodyLow;
          maximumBody = bodyHigh;
        }
      }
      bullishObs.insert(0, _IctObData(maximumBody, minimumBody));
    }

    for (int j = bullishObs.length - 1; j >= 0; j--) {
      final element = bullishObs[j];
      if (!element.breaker) {
        // Invalidate only on a candle CLOSE below the OB lower boundary.
        // A wick or an opening gap below the zone is not sufficient.
        if (candle['close']! < element.bottom) {
          element.breaker = true;
        }
      } else if (candle['close']! > element.top) {
        bullishObs.removeAt(j);
      }
    }
  }

  if (bullishObs.isEmpty) return null;
  final latest = bullishObs.first;
  if (currentPrice <= latest.top) return null;
  final distance = ((currentPrice - latest.top) / currentPrice) * 100.0;
  return <String, Object>{
    'low': latest.bottom,
    'high': latest.top,
    'distance': distance,
    'breaker': latest.breaker,
  };
}

class _IctObData {
  final double top;
  final double bottom;
  bool breaker;
  _IctObData(this.top, this.bottom) : breaker = false;
}
