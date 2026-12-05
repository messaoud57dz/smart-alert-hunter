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
    expect(result.score, 5); // FVG carries five points out of the full 100.
  });


  test('OB-only confirmations cannot report a perfect 100-point score', () {
    const bars = <StrategyBar>[
      StrategyBar(open: 9, high: 10, low: 8, close: 9, volume: 100),
      StrategyBar(open: 9, high: 10, low: 8, close: 9, volume: 100),
      StrategyBar(open: 9, high: 10, low: 8, close: 9, volume: 100),
    ];
    final result = StrategyEngine.evaluate(
      bars,
      currentPrice: 9,
      enabled: const <String, bool>{'ob1d': true, 'ob4h': true},
      hasOb1d: true,
      hasOb4h: true,
    );
    expect(result.score, 35);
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

  test('strict mode requires every enabled strategy, points mode keeps candidate', () {
    const signals = <String, bool>{'fvg': true, 'ema': false};
    const enabled = <String, bool>{'fvg': true, 'ema': true};

    expect(StrategyEngine.passesMode(signals, enabled, 'strict'), isFalse);
    expect(StrategyEngine.passesMode(signals, enabled, 'points'), isTrue);
    expect(StrategyEngine.passesAllEnabled(signals, enabled), isFalse);
  });
}
