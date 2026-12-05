import 'dart:math' as math;

/// Market candle used by the optional strategy engine. ICT OB remains in its
/// original, separately maintained implementation.
class StrategyBar {
  final double open;
  final double high;
  final double low;
  final double close;
  final double volume;

  const StrategyBar({
    required this.open,
    required this.high,
    required this.low,
    required this.close,
    this.volume = 0,
  });
}

class StrategyEvaluation {
  final Map<String, bool> signals;
  final double score;
  final double? fvgLow;
  final double? fvgHigh;
  final double? fvgDistance;
  final double? ema20;
  final double? ema50;
  final double? ema200;
  final double? rsi14;
  final double volumeRatio;

  const StrategyEvaluation({
    required this.signals,
    required this.score,
    this.fvgLow,
    this.fvgHigh,
    this.fvgDistance,
    this.ema20,
    this.ema50,
    this.ema200,
    this.rsi14,
    this.volumeRatio = 0,
  });

  bool get hasFvg => fvgLow != null && fvgHigh != null;
  bool get hasAnySignal => signals.values.any((value) => value);
}

class StrategyEngine {
  static const Map<String, double> weights = <String, double>{
    'ob1d': 20,
    'ob4h': 15,
    'ema': 10,
    'rsi': 10,
    'volume': 10,
    'liquiditySweep': 15,
    'mss': 15,
    'fvg': 5,
  };

  static double? _ema(List<double> values, int period) {
    if (values.length < period) return null;
    final alpha = 2 / (period + 1);
    var result = values.take(period).reduce((a, b) => a + b) / period;
    for (final value in values.skip(period)) {
      result = value * alpha + result * (1 - alpha);
    }
    return result;
  }

  static double? _rsi(List<double> closes, int period) {
    if (period < 2 || closes.length <= period) return null;

    // Wilder's RSI: seed with the first period's average gain/loss, then
    // smooth each subsequent candle using (previous * (period - 1) + current) / period.
    var averageGain = 0.0;
    var averageLoss = 0.0;
    for (var i = 1; i <= period; i++) {
      final change = closes[i] - closes[i - 1];
      if (change > 0) {
        averageGain += change;
      } else if (change < 0) {
        averageLoss -= change;
      }
    }
    averageGain /= period;
    averageLoss /= period;

    for (var i = period + 1; i < closes.length; i++) {
      final change = closes[i] - closes[i - 1];
      final gain = change > 0 ? change : 0.0;
      final loss = change < 0 ? -change : 0.0;
      averageGain = ((averageGain * (period - 1)) + gain) / period;
      averageLoss = ((averageLoss * (period - 1)) + loss) / period;
    }

    if (averageGain == 0 && averageLoss == 0) return 50;
    if (averageLoss == 0) return 100;
    if (averageGain == 0) return 0;
    final relativeStrength = averageGain / averageLoss;
    return 100 - (100 / (1 + relativeStrength));
  }

  static StrategyEvaluation evaluate(
    List<StrategyBar> bars, {
    required double currentPrice,
    required Map<String, bool> enabled,
    bool hasOb1d = false,
    bool hasOb4h = false,
    int rsiPeriod = 14,
    double volumeMultiplier = 1.5,
    int structureLookback = 10,
  }) {
    final signals = <String, bool>{
      'ob1d': enabled['ob1d'] == true && hasOb1d,
      'ob4h': enabled['ob4h'] == true && hasOb4h,
      'ema': false,
      'rsi': false,
      'volume': false,
      'liquiditySweep': false,
      'mss': false,
      'fvg': false,
    };
    if (bars.isEmpty) {
      return StrategyEvaluation(signals: signals, score: 0);
    }

    final closes = bars.map((bar) => bar.close).toList();
    final ema20 = _ema(closes, 20);
    final ema50 = _ema(closes, 50);
    final ema200 = _ema(closes, 200);
    final rsi = _rsi(closes, rsiPeriod);
    final previousRsi = closes.length > rsiPeriod + 1
        ? _rsi(closes.sublist(0, closes.length - 1), rsiPeriod)
        : null;

    if (enabled['ema'] == true &&
        ema20 != null && ema50 != null && ema200 != null) {
      signals['ema'] = currentPrice > ema20 && ema20 > ema50 && ema50 > ema200;
    }
    if (enabled['rsi'] == true && rsi != null && previousRsi != null) {
      signals['rsi'] = rsi > previousRsi && rsi <= 50;
    }

    var volumeRatio = 0.0;
    if (bars.length >= 21) {
      final averageVolume = bars
              .sublist(bars.length - 21, bars.length - 1)
              .map((bar) => bar.volume)
              .reduce((a, b) => a + b) /
          20;
      if (averageVolume > 0) {
        volumeRatio = bars.last.volume / averageVolume;
        if (enabled['volume'] == true) {
          signals['volume'] = volumeRatio >= volumeMultiplier &&
              bars.last.close > bars.last.open;
        }
      }
    }

    final lookback = math.min(structureLookback, bars.length - 1).toInt();
    if (lookback >= 2) {
      final previous = bars.sublist(bars.length - lookback - 1, bars.length - 1);
      final priorLow = previous.map((bar) => bar.low).reduce((a, b) => a < b ? a : b);
      final priorHigh = previous.map((bar) => bar.high).reduce((a, b) => a > b ? a : b);
      final latest = bars.last;
      if (enabled['liquiditySweep'] == true) {
        signals['liquiditySweep'] =
            latest.low < priorLow && latest.close > priorLow;
      }
      if (enabled['mss'] == true) {
        signals['mss'] = latest.close > priorHigh;
      }
    }

    double? fvgLow;
    double? fvgHigh;
    double? fvgDistance;
    if (enabled['fvg'] == true && bars.length >= 3) {
      // Find the newest unfilled bullish three-candle imbalance.
      for (var i = bars.length - 1; i >= 2; i--) {
        final lower = bars[i - 2].high;
        final upper = bars[i].low;
        if (upper <= lower || currentPrice <= upper) continue;
        final laterBars = bars.skip(i + 1);
        final fullyFilled = laterBars.any((bar) => bar.low <= lower);
        if (fullyFilled) continue;
        fvgLow = lower;
        fvgHigh = upper;
        fvgDistance = ((currentPrice - upper) / currentPrice) * 100;
        signals['fvg'] = true;
        break;
      }
    }

    var earned = 0.0;
    var available = 0.0;
    for (final entry in weights.entries) {
      if (enabled[entry.key] == true) {
        available += entry.value;
        if (signals[entry.key] == true) earned += entry.value;
      }
    }
    final score = available == 0 ? 0.0 : (earned / available) * 100;

    return StrategyEvaluation(
      signals: signals,
      score: score.clamp(0, 100).toDouble(),
      fvgLow: fvgLow,
      fvgHigh: fvgHigh,
      fvgDistance: fvgDistance,
      ema20: ema20,
      ema50: ema50,
      ema200: ema200,
      rsi14: rsi,
      volumeRatio: volumeRatio,
    );
  }

  /// The three display modes are intentionally separate from signal detection.
  /// points: retain candidates and rank by score.
  /// strict: every enabled strategy must confirm.
  /// hybrid: retain candidates, but mark only those passing all enabled checks.
  static bool passesMode(
    Map<String, bool> signals,
    Map<String, bool> enabled,
    String mode,
  ) {
    final active = enabled.keys.where((key) => enabled[key] == true).toList();
    if (active.isEmpty) return true;
    if (mode == 'strict') {
      return active.every((key) => signals[key] == true);
    }
    return true;
  }

  static bool passesAllEnabled(
    Map<String, bool> signals,
    Map<String, bool> enabled,
  ) {
    final active = enabled.keys.where((key) => enabled[key] == true).toList();
    return active.isEmpty || active.every((key) => signals[key] == true);
  }
}
