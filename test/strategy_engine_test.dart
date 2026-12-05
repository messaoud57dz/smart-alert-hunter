import 'package:flutter_test/flutter_test.dart';
import 'package:smart_alert_hunter/strategy_engine.dart';

void main() {
  test('FVG can be evaluated independently from ICT OB', () {
    const bars = <StrategyBar>[
      StrategyBar(open: 9.0, high: 10.0, low: 8.0, close: 9.5, volume: 100),
      StrategyBar(open: 9.5, high: 11.0, low: 9.0, close: 10.5, volume: 100),
      StrategyBar(open: 12.5, high: 13.5, low: 12.0, close: 13.0, volume: 100),
    ];

    final result = StrategyEngine.evaluate(
      bars,
      currentPrice: 13.0,
      enabled: const <String, bool>{'fvg': true},
    );

    expect(result.signals['fvg'], isTrue);
    expect(result.signals['ob1d'], isFalse);
    expect(result.signals['ob4h'], isFalse);
    expect(result.hasFvg, isTrue);
    expect(result.score, 100);
  });

  test('all optional strategies disabled does not add hidden requirements', () {
    const bars = <StrategyBar>[
      StrategyBar(open: 9, high: 10, low: 8, close: 9, volume: 100),
      StrategyBar(open: 9, high: 10, low: 8, close: 9, volume: 100),
      StrategyBar(open: 9, high: 10, low: 8, close: 9, volume: 100),
    ];

    final result = StrategyEngine.evaluate(
      bars,
      currentPrice: 9,
      enabled: const <String, bool>{},
    );

    expect(result.score, 0);
    expect(result.hasAnySignal, isFalse);
    expect(StrategyEngine.passesMode(result.signals, const {}, 'strict'), isTrue);
  });

  test('RSI uses Wilder smoothing and detects a rising oversold reading', () {
    final closes = <double>[
      ...List<double>.generate(15, (index) => 100 - index.toDouble()),
      87,
    ];
    final bars = <StrategyBar>[];
    for (var i = 0; i < closes.length; i++) {
      final open = i == 0 ? closes[i] : closes[i - 1];
      final close = closes[i];
      bars.add(StrategyBar(
        open: open,
        high: (open > close ? open : close) + 0.2,
        low: (open < close ? open : close) - 0.2,
        close: close,
        volume: 100,
      ));
    }

    final result = StrategyEngine.evaluate(
      bars,
      currentPrice: 87,
      enabled: const <String, bool>{'rsi': true},
      rsiPeriod: 14,
    );

    expect(result.rsi14, closeTo(7.14, 0.02));
    expect(result.signals['rsi'], isTrue);
    expect(result.score, 100);
  });

  test('flat market produces neutral RSI instead of an overbought reading', () {
    final bars = List<StrategyBar>.generate(
      16,
      (_) => const StrategyBar(
        open: 10, high: 10.2, low: 9.8, close: 10, volume: 100,
      ),
    );

    final result = StrategyEngine.evaluate(
      bars,
      currentPrice: 10,
      enabled: const <String, bool>{'rsi': true},
      rsiPeriod: 14,
    );

    expect(result.rsi14, 50);
    expect(result.signals['rsi'], isFalse);
  });

  test('strict mode requires every enabled strategy, points mode keeps candidate', () {
    const signals = <String, bool>{'fvg': true, 'ema': false};
    const enabled = <String, bool>{'fvg': true, 'ema': true};

    expect(StrategyEngine.passesMode(signals, enabled, 'strict'), isFalse);
    expect(StrategyEngine.passesMode(signals, enabled, 'points'), isTrue);
    expect(StrategyEngine.passesAllEnabled(signals, enabled), isFalse);
  });
}
