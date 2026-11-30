import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

void main() => runApp(const SmartAlertApp());

class SmartAlertApp extends StatelessWidget {
  const SmartAlertApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'Smart Alert Hunter',
        theme: ThemeData(
          colorSchemeSeed: Colors.teal,
          useMaterial3: true,
        ),
        home: const ScannerPage(),
      );
}

class Coin {
  final String symbol;
  final double price;
  final double volume;

  Coin(this.symbol, this.price, this.volume);
}

class Candle {
  final double open;
  final double high;
  final double low;
  final double close;

  Candle(this.open, this.high, this.low, this.close);
}

class ObZone {
  final double low;
  final double high;
  final double distance;
  final bool breaker;

  ObZone(
    this.low,
    this.high,
    this.distance, {
    this.breaker = false,
  });
}

class _IctOb {
  final double top;
  final double bottom;
  bool breaker;

  _IctOb(this.top, this.bottom) : breaker = false;
}

class CoinAnalysisResult {
  final String symbol;
  final ObZone? dailyZone;
  final ObZone? fourHourZone;

  CoinAnalysisResult(
    this.symbol,
    this.dailyZone,
    this.fourHourZone,
  );
}

class ScannerPage extends StatefulWidget {
  const ScannerPage({super.key});

  @override
  State<ScannerPage> createState() => _ScannerPageState();
}

class _ScannerPageState extends State<ScannerPage> {

  @override
  void initState() {
    super.initState();
    _restoreSavedScan();
  }

  Future<void> _restoreSavedScan() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('smart_alert_hunter_latest_scan');
      if (raw == null) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final savedHistory = prefs.getStringList('smart_alert_hunter_scan_history') ?? <String>[];
      final restoredHistory = savedHistory.map((entry) => jsonDecode(entry) as Map<String, dynamic>).toList();
      final restoredCoins = (data['coins'] as List<dynamic>).map((item) {
        final row = item as Map<String, dynamic>;
        return Coin(row['symbol'] as String, (row['price'] as num).toDouble(), (row['volume'] as num).toDouble());
      }).toList();
      Map<String, ObZone?> readZones(String key) {
        final source = (data[key] as Map<String, dynamic>? ?? {});
        return source.map((symbol, value) {
          if (value == null) return MapEntry(symbol, null);
          final z = value as Map<String, dynamic>;
          return MapEntry(symbol, ObZone((z['low'] as num).toDouble(), (z['high'] as num).toDouble(), (z['distance'] as num).toDouble(), breaker: z['breaker'] as bool? ?? false));
        });
      }
      if (!mounted) return;
      setState(() {
        coins = restoredCoins;
        scanHistory = restoredHistory;
        obZones1D
          ..clear()
          ..addAll(readZones('ob1d'));
        obZones4H
          ..clear()
          ..addAll(readZones('ob4h'));
        analyzedSymbols
          ..clear()
          ..addAll((data['analyzed'] as List<dynamic>? ?? []).cast<String>());
        hasAnalysisRun = data['hasAnalysisRun'] as bool? ?? false;
        final time = data['lastScanAt'] as String?;
        lastScanAt = time == null ? null : DateTime.tryParse(time);
        status = 'تم استرجاع آخر نتائج الفحص المحفوظة';
        pairMode = data['pairMode'] as String? ?? pairMode;
        customSymbol = data['customSymbol'] as String? ?? customSymbol;
        maxPrice = (data['maxPrice'] as num?)?.toDouble();
        minVolume = (data['minVolume'] as num?)?.toDouble() ?? 500000;
        analysisMode = data['analysisMode'] as String? ?? analysisMode;
        proximityPercent = (data['proximityPercent'] as num?)?.toDouble();
        proximityTarget = data['proximityTarget'] as String? ?? proximityTarget;
      });
    } catch (_) {
      // تجاهل ملف حفظ قديم أو غير مكتمل، مع إبقاء التطبيق قابلاً للاستخدام.
    }
  }

  Future<void> _saveLatestScan() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      Map<String, dynamic> writeZones(Map<String, ObZone?> zones) => zones.map((symbol, zone) => MapEntry(symbol, zone == null ? null : {
        'low': zone.low, 'high': zone.high, 'distance': zone.distance, 'breaker': zone.breaker,
      }));
      await prefs.setString('smart_alert_hunter_latest_scan', jsonEncode({
        'coins': coins.map((c) => {'symbol': c.symbol, 'price': c.price, 'volume': c.volume}).toList(),
        'ob1d': writeZones(obZones1D),
        'ob4h': writeZones(obZones4H),
        'analyzed': analyzedSymbols.toList(),
        'hasAnalysisRun': hasAnalysisRun,
        'lastScanAt': lastScanAt?.toIso8601String(),
        'pairMode': pairMode,
        'customSymbol': customSymbol,
        'maxPrice': maxPrice,
        'minVolume': minVolume,
        'analysisMode': analysisMode,
        'proximityPercent': proximityPercent,
        'proximityTarget': proximityTarget,
      }));
      final history = prefs.getStringList('smart_alert_hunter_scan_history') ?? <String>[];
      history.insert(0, jsonEncode({
        'scannedAt': lastScanAt?.toIso8601String(),
        'totalPairs': coins.length,
        'valid1D': obZones1D.values.where(isValidZone).length,
        'valid4H': obZones4H.values.where(isValidZone).length,
        'validCoins': displayedCoins.length,
        'coins': displayedCoins.take(50).map((coin) {
          final d = obZones1D[coin.symbol];
          final h = obZones4H[coin.symbol];
          return {
            'symbol': coin.symbol,
            'price': coin.price,
            'volume': coin.volume,
            'ob1d': d == null ? null : {'low': d.low, 'high': d.high, 'distance': d.distance, 'breaker': d.breaker},
            'ob4h': h == null ? null : {'low': h.low, 'high': h.high, 'distance': h.distance, 'breaker': h.breaker},
          };
        }).toList(),
      }));
      if (history.length > 30) history.removeRange(30, history.length);
      await prefs.setStringList('smart_alert_hunter_scan_history', history);
      final restoredHistory = history.map((entry) => jsonDecode(entry) as Map<String, dynamic>).toList();
      if (mounted) setState(() => scanHistory = restoredHistory);
    } catch (_) {
      // لا نوقف الفحص إذا تعذر الحفظ المحلي.
    }
  }
  bool loading = false;
  bool analyzing = false;
  int analyzedProgress = 0;
  int analysisTotal = 0;
  double get analysisProgress => analysisTotal == 0 ? 0.0 : (analyzedProgress / analysisTotal).clamp(0.0, 1.0).toDouble();
  bool hasAnalysisRun = false;
  int selectedTab = 0;
  String resultFilter = '1d';
  List<Coin> get filteredCoins {
    final values = displayedCoins;
    if (resultFilter == '1d') return values.where((c) => isValidZone(obZones1D[c.symbol])).toList();
    if (resultFilter == '4h') return values.where((c) => isValidZone(obZones4H[c.symbol])).toList();
    if (resultFilter == 'both') return values.where((c) => isValidZone(obZones1D[c.symbol]) && isValidZone(obZones4H[c.symbol])).toList();
    return values;
  }
  DateTime? lastScanAt;
  static const Color neon = Color(0xFF39FF14);
  // شروط الفحص التي يختارها المستخدم من نافذة الشروط
  String pairMode = 'usdt';
  String customSymbol = '';
  double? maxPrice = 1.0;
  double minVolume = 500000;
  String analysisMode = 'both'; // both, 1d, 4h
  double? proximityPercent = 5.0;
  String proximityTarget = '1d'; // 1d, 4h, both
  bool showAllPairs = false;
  String reportSearch = '';
  String reportFrameFilter = 'all';
  String reportPeriodFilter = 'all';
  List<Map<String, dynamic>> scanHistory = [];

  Future<void> runFullScan() async { final ok = await scan(); if (!ok || !mounted || coins.isEmpty) return; await analyzeOrderBlocks(); if (mounted) setState(() { lastScanAt = DateTime.now(); selectedTab = 2; }); }

  String status = 'اضغط على تحديث لجلب أزواج Binance Spot';

  List<Coin> coins = [];

  final Map<String, ObZone?> obZones1D = {};
  final Map<String, ObZone?> obZones4H = {};
  final Set<String> analyzedSymbols = {};

  static const int swingLookback = 10;
  static const int candleLimit = 1000;

  bool isValidZone(ObZone? zone) =>
      zone != null && !zone.breaker;

  // أقرب منطقة صالحة بين 1D و4H
  double? nearestValidDistance(String symbol) {
    final distances = <double>[];

    final daily = obZones1D[symbol];
    final fourHour = obZones4H[symbol];

    if (isValidZone(daily)) {
      distances.add(daily!.distance);
    }

    if (isValidZone(fourHour)) {
      distances.add(fourHour!.distance);
    }

    if (distances.isEmpty) return null;

    return distances.reduce(
      (a, b) => a < b ? a : b,
    );
  }

  // عرض العملات الصالحة فقط بعد التحليل
  // وترتيبها من الأقرب إلى الأبعد
  List<Coin> get displayedCoins {
    if (!hasAnalysisRun) {
      return List<Coin>.from(coins);
    }

    final result = coins.where((coin) {
      if (!analyzedSymbols.contains(coin.symbol)) return false;
      final daily = isValidZone(obZones1D[coin.symbol]);
      final fourHour = isValidZone(obZones4H[coin.symbol]);
      if (analysisMode == '1d' && !daily) return false;
      if (analysisMode == '4h' && !fourHour) return false;
      if (analysisMode == 'both' && !daily && !fourHour) return false;
      if (proximityPercent != null) {
        final nearDaily = isValidZone(obZones1D[coin.symbol]) &&
            obZones1D[coin.symbol]!.distance <= proximityPercent!;
        final nearFourHour = isValidZone(obZones4H[coin.symbol]) &&
            obZones4H[coin.symbol]!.distance <= proximityPercent!;
        final isNearTarget = proximityTarget == '1d'
            ? nearDaily
            : proximityTarget == '4h'
                ? nearFourHour
                : nearDaily || nearFourHour;
        if (!isNearTarget) return false;
      }
      return true;
    }).toList();

    result.sort((a, b) {
      final distanceA =
          nearestValidDistance(a.symbol) ?? double.infinity;

      final distanceB =
          nearestValidDistance(b.symbol) ?? double.infinity;

      return distanceA.compareTo(distanceB);
    });

    return result;
  }

  int get coinsWithBothZones => coins.where((coin) =>
      analyzedSymbols.contains(coin.symbol) &&
      isValidZone(obZones1D[coin.symbol]) &&
      isValidZone(obZones4H[coin.symbol])).length;

  // =====================================================
  // فحص السوق - الشروط الأصلية دون تغيير
  // =====================================================

  Future<bool> scan() async {
    setState(() { loading = true; analyzedProgress = 0; analysisTotal = 0; status = 'جارٍ الاتصال بـ Binance...'; });

    try {
      final response = await http.get(
        Uri.parse(
          'https://api.binance.com/api/v3/ticker/24hr',
        ),
      ).timeout(const Duration(seconds: 20));

      if (response.statusCode != 200) {
        throw Exception(
          'استجابة Binance: ${response.statusCode}',
        );
      }

      final data =
          jsonDecode(response.body) as List<dynamic>;

      final found = <Coin>[];

      for (final item in data) {
        final row = item as Map<String, dynamic>;

        final symbol = row['symbol']?.toString() ?? '';

        if (!symbol.endsWith('USDT')) continue;

        final price = double.tryParse(
              row['lastPrice']?.toString() ?? '',
            ) ??
            0;

        final volume = double.tryParse(
              row['quoteVolume']?.toString() ?? '',
            ) ??
            0;

        final pairAllowed = pairMode == 'all'
            ? true
            : pairMode == 'custom'
                ? symbol.toUpperCase() == customSymbol.trim().toUpperCase()
                : symbol.endsWith('USDT');
        final priceAllowed = maxPrice == null || price <= maxPrice!;
        final volumeAllowed = volume >= minVolume;
        if (price > 0 && pairAllowed && priceAllowed && volumeAllowed) {
          found.add(Coin(symbol, price, volume));
        }
      }

      found.sort(
        (a, b) => b.volume.compareTo(a.volume),
      );

      if (!mounted) return false;

      setState(() {
        hasAnalysisRun = false;
        obZones1D.clear();
        obZones4H.clear();
        analyzedSymbols.clear();
        coins = found;
        status =
            'تم الفحص: ${found.length} زوجاً يطابق شروط السعر والسيولة';
      });
      return true;
    } catch (e) {
      if (!mounted) return false;

      setState(() { status = 'تعذر الفحص: $e'; });
      return false;
    } finally {
      if (mounted) {
        setState(() => loading = false);
      }
    }
  }

  // =====================================================
  // ICT Bullish Order Block - المنطق الأصلي
  // =====================================================

  ObZone? findBullishOb(
    List<Candle> candles,
    double currentPrice,
  ) {
    if (candles.length < swingLookback + 5) {
      return null;
    }

    int os = 0;

    double? swingTop;
    int? swingTopIndex;
    bool swingTopCrossed = false;

    final bullishObs = <_IctOb>[];

    for (int i = 0; i < candles.length; i++) {
      if (i >= swingLookback) {
        final pivotIndex = i - swingLookback;
        final windowStart = i - swingLookback + 1;

        double upper = candles[windowStart].high;
        double lower = candles[windowStart].low;

        for (int j = windowStart + 1; j <= i; j++) {
          upper = math.max(upper, candles[j].high);
          lower = math.min(lower, candles[j].low);
        }

        int newOs = os;

        if (candles[pivotIndex].high > upper) {
          newOs = 0;
        } else if (candles[pivotIndex].low < lower) {
          newOs = 1;
        }

        if (newOs == 0 && os != 0) {
          swingTop = candles[pivotIndex].high;
          swingTopIndex = pivotIndex;
          swingTopCrossed = false;
        }

        os = newOs;
      }

      final candle = candles[i];

      if (swingTop != null &&
          swingTopIndex != null &&
          !swingTopCrossed &&
          candle.close > swingTop) {
        swingTopCrossed = true;

        final previousIndex = i - 1;

        double minimumBody = math.min(
          candles[previousIndex].open,
          candles[previousIndex].close,
        );

        double maximumBody = math.max(
          candles[previousIndex].open,
          candles[previousIndex].close,
        );

        for (int j = previousIndex;
            j > swingTopIndex;
            j--) {
          final bodyLow = math.min(
            candles[j].open,
            candles[j].close,
          );

          final bodyHigh = math.max(
            candles[j].open,
            candles[j].close,
          );

          if (bodyLow <= minimumBody) {
            minimumBody = bodyLow;
            maximumBody = bodyHigh;
          }
        }

        bullishObs.insert(
          0,
          _IctOb(
            maximumBody,
            minimumBody,
          ),
        );
      }

      for (int j = bullishObs.length - 1;
          j >= 0;
          j--) {
        final element = bullishObs[j];

        if (!element.breaker) {
          final bodyLow = math.min(
            candle.close,
            candle.open,
          );

          if (bodyLow < element.bottom) {
            element.breaker = true;
          }
        } else {
          if (candle.close > element.top) {
            bullishObs.removeAt(j);
          }
        }
      }
    }

    if (bullishObs.isEmpty) {
      return null;
    }

    final latest = bullishObs.first;

    if (currentPrice <= latest.top) {
      return null;
    }

    final distance =
        ((currentPrice - latest.top) / currentPrice) * 100;

    return ObZone(
      latest.bottom,
      latest.top,
      distance,
      breaker: latest.breaker,
    );
  }

  // =====================================================
  // تحميل الشموع وتحليل الفريم
  // =====================================================

  Future<ObZone?> analyzeCoin(
    Coin coin,
    String interval,
  ) async {
    try {
      final uri = Uri.https(
        'api.binance.com',
        '/api/v3/klines',
        {
          'symbol': coin.symbol,
          'interval': interval,
          'limit': '$candleLimit',
        },
      );

      final response = await http.get(uri).timeout(
        const Duration(seconds: 20),
      );

      if (response.statusCode != 200) {
        return null;
      }

      final data = jsonDecode(response.body) as List;

      final candles = data.map((row) {
        return Candle(
          double.parse(row[1].toString()),
          double.parse(row[2].toString()),
          double.parse(row[3].toString()),
          double.parse(row[4].toString()),
        );
      }).toList();

      return findBullishOb(
        candles,
        coin.price,
      );
    } catch (_) {
      return null;
    }
  }

  // =====================================================
  // تحليل 1D و4H
  // =====================================================

  Future<void> analyzeOrderBlocks() async {
    if (coins.isEmpty || analyzing) return;

    setState(() {
      analyzing = true;
      analyzedProgress = 0;
      analysisTotal = coins.length;
      hasAnalysisRun = true;

      obZones1D.clear();
      obZones4H.clear();
      analyzedSymbols.clear();

      status =
          'جارٍ تحليل ICT Order Blocks على 1D و4H...';
    });

    try {
      const batchSize = 3;

      for (int i = 0; i < coins.length; i += batchSize) {
        final end = (i + batchSize < coins.length)
            ? i + batchSize
            : coins.length;

        final batch = coins.sublist(i, end);

        final results =
            await Future.wait<CoinAnalysisResult>(
          batch.map((coin) async {
            final zones = await Future.wait<ObZone?>([
              analysisMode == '4h' ? Future.value(null) : analyzeCoin(coin, '1d'),
              analysisMode == '1d' ? Future.value(null) : analyzeCoin(coin, '4h'),
            ]);

            return CoinAnalysisResult(
              coin.symbol,
              zones[0],
              zones[1],
            );
          }),
        );

        if (!mounted) return;

        setState(() {
          for (final result in results) {
            obZones1D[result.symbol] =
                result.dailyZone;

            obZones4H[result.symbol] =
                result.fourHourZone;

            analyzedSymbols.add(result.symbol);
          }
          analyzedProgress = analyzedSymbols.length;

          final valid1D = obZones1D.values
              .where(isValidZone)
              .length;

          final valid4H = obZones4H.values
              .where(isValidZone)
              .length;

          final validCoins = displayedCoins.length;

          status =
              'تم تحليل ${analyzedSymbols.length} من ${coins.length} زوجاً'
              ' | ICT OB 1D: $valid1D'
              ' | ICT OB 4H: $valid4H'
              ' | العملات الصالحة: $validCoins';
        });
      }
    } catch (e) {
      if (!mounted) return;

      setState(() {
        status = 'تعذر التحليل: $e';
      });
    } finally {
      if (mounted) {
        setState(() {
          analyzing = false;

          status += displayedCoins.isEmpty
              ? ' | لا توجد عملات لديها OB صالح'
              : ' | الترتيب من الأقرب إلى الأبعد';
        });
        lastScanAt = DateTime.now();
        await _saveLatestScan();
      }
    }
  }

  // =====================================================
  // عرض معلومات المنطقة الصالحة فقط
  // =====================================================

  Widget buildZoneInfo(
    String timeframe,
    ObZone? zone,
    Color color,
  ) {
    if (!isValidZone(zone)) {
      return const SizedBox.shrink();
    }

    return Padding(
      padding: const EdgeInsets.only(top: 5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'ICT Bullish OB ($timeframe): '
            '${zone!.low} - ${zone.high}',
            style: TextStyle(
              color: color,
              fontWeight: FontWeight.bold,
            ),
          ),

          Text(
            'منطقة طلب صالحة وفق شروط ICT',
            style: TextStyle(
              color: color,
              fontSize: 12,
            ),
          ),

          Text(
            'البعد عن المنطقة: '
            '${zone.distance.toStringAsFixed(2)}%',
            style: TextStyle(
              color: color,
            ),
          ),
        ],
      ),
    );
  }



  Widget panel(Widget child) => Container(
    margin: const EdgeInsets.all(7),
    padding: const EdgeInsets.all(13),
    decoration: BoxDecoration(
      gradient: const LinearGradient(colors: [Color(0xFF063719), Color(0xFF001609)]),
      borderRadius: BorderRadius.circular(20),
      border: Border.all(color: neon.withOpacity(.9), width: 1.3),
      boxShadow: [BoxShadow(color: neon.withOpacity(.18), blurRadius: 10)],
    ),
    child: child,
  );

  Widget _metric(String value, String label, IconData icon) => Expanded(
    child: Container(
      margin: const EdgeInsets.symmetric(horizontal: 3),
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
      decoration: BoxDecoration(
        color: const Color(0xFF03250F),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: neon.withOpacity(.75)),
      ),
      child: Column(children: [
        Icon(icon, color: neon, size: 22),
        const SizedBox(height: 4),
        Text(value, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 19)),
        Text(label, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 11)),
      ]),
    ),
  );

  String _priceText(double? value) => value == null ? 'بدون حد' : value.toString();
  String _volumeText(double value) => value >= 1000000 ? '${(value / 1000000).toStringAsFixed(value % 1000000 == 0 ? 0 : 1)}M USDT' : '${(value / 1000).toStringAsFixed(0)}K USDT';

  String _conditionsSummary() {
    final pairs = pairMode == 'all' ? 'جميع الأزواج' : pairMode == 'custom' ? customSymbol : 'أزواج USDT';
    final timeframe = analysisMode == 'both' ? '1D + 4H' : analysisMode.toUpperCase();
    final target = proximityTarget == '1d' ? 'OB يومي 1D' : proximityTarget == '4h' ? 'OB أربع ساعات 4H' : 'إحدى المنطقتين 1D أو 4H';
    return '$pairs  •  السعر ≤ ${_priceText(maxPrice)}  •  حجم 24 ساعة ≥ ${_volumeText(minVolume)}  •  $timeframe  •  اقتراب ${proximityPercent == null ? 'بدون شرط' : '≤ ${proximityPercent}%'} من $target';
  }

  Future<void> _copy(String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('تم النسخ'), duration: Duration(milliseconds: 800)),
    );
  }

  Widget _copyField(String label, String value, {Color color = Colors.white, double fontSize = 15}) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
    decoration: BoxDecoration(
      color: Colors.transparent,
      border: Border.all(color: color.withOpacity(.85)),
      borderRadius: BorderRadius.circular(11),
    ),
    child: Row(mainAxisSize: MainAxisSize.min, children: [
      Flexible(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(label, style: TextStyle(color: color.withOpacity(.8), fontSize: 10)),
        Text(value, textDirection: TextDirection.ltr, style: TextStyle(color: color, fontSize: fontSize, fontWeight: FontWeight.bold)),
      ])),
      IconButton(
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
        padding: EdgeInsets.zero,
        onPressed: () => _copy(value),
        icon: Icon(Icons.copy, color: color, size: 17),
      ),
    ]),
  );

  Widget _zoneCard(String timeframe, ObZone? zone, Color tint) {
    if (!isValidZone(zone)) return const SizedBox.shrink();
    final z = zone!;
    return Container(
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: tint.withOpacity(.10),
        border: Border.all(color: tint.withOpacity(.9)),
        borderRadius: BorderRadius.circular(13),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('ICT Bullish OB $timeframe', style: TextStyle(color: tint, fontWeight: FontWeight.bold, fontSize: 12)),
        Wrap(spacing: 5, runSpacing: 5, children: [
          _copyField('السعر العلوي', z.high.toString(), color: tint, fontSize: 10),
          _copyField('السعر السفلي', z.low.toString(), color: tint, fontSize: 10),
        ]),
        Align(alignment: Alignment.centerLeft, child: Text('المسافة: ${z.distance.toStringAsFixed(2)}%', style: TextStyle(color: tint, fontWeight: FontWeight.bold))),
      ]),
    );
  }

  Widget _coinCard(Coin coin, int index) {
    final daily = obZones1D[coin.symbol];
    final four = obZones4H[coin.symbol];
    final nearest = nearestValidDistance(coin.symbol);
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      padding: const EdgeInsets.all(7),
      decoration: BoxDecoration(
        gradient: const LinearGradient(colors: [Color(0xFFE9FFE9), Color(0xFFC9F6D2)]),
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: neon, width: 1.2),
        boxShadow: [BoxShadow(color: neon.withOpacity(.17), blurRadius: 8)],
      ),
      child: Column(children: [
        Row(children: [
          CircleAvatar(radius: 13, backgroundColor: const Color(0xFF087B25), child: Text('${index + 1}', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold))),
          const SizedBox(width: 7),
          Expanded(child: _copyField('العملة', coin.symbol, color: const Color(0xFF075A20), fontSize: 14)),
          const SizedBox(width: 6),
          _copyField('السعر الحالي', coin.price.toString(), color: const Color(0xFF075A20), fontSize: 13),
        ]),
        const SizedBox(height: 4),
        Row(children: [
          const Icon(Icons.bar_chart, color: Color(0xFF078B38), size: 20),
          const SizedBox(width: 4),
          Expanded(child: Text('حجم 24 ساعة: ${_volumeText(coin.volume)}', style: const TextStyle(color: Color(0xFF075A20), fontWeight: FontWeight.w600, fontSize: 11))),
          Text(nearest == null ? 'لا توجد منطقة' : 'أقرب منطقة: ${nearest.toStringAsFixed(2)}%', style: const TextStyle(color: Color(0xFF075A20), fontWeight: FontWeight.bold, fontSize: 11)),
        ]),
        _zoneCard('1D', daily, const Color(0xFF0754B8)),
        _zoneCard('4H', four, const Color(0xFF168BE8)),
      ]),
    );
  }

  void _openConditions() {
    final customPriceController = TextEditingController(text: maxPrice?.toString() ?? '');
    final customVolumeController = TextEditingController(text: minVolume.toStringAsFixed(0));
    final symbolController = TextEditingController(text: customSymbol);
    final customDistanceController = TextEditingController(text: proximityPercent?.toString() ?? '');
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF001B0B),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (sheetContext) => StatefulBuilder(builder: (context, setSheet) {
        Widget section(String title, Widget child, IconData icon) => Container(
          margin: const EdgeInsets.symmetric(vertical: 5),
          decoration: BoxDecoration(
            color: const Color(0xFF042A13),
            border: Border.all(color: neon.withOpacity(.8)),
            borderRadius: BorderRadius.circular(15),
          ),
          child: ExpansionTile(
            initiallyExpanded: true,
            iconColor: neon,
            collapsedIconColor: neon,
            leading: Icon(icon, color: neon),
            title: Text(title, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            children: [Padding(padding: const EdgeInsets.fromLTRB(10, 0, 10, 12), child: child)],
          ),
        );
        Widget choice<T>(String title, T value, T current, ValueChanged<T> change) => RadioListTile<T>(
          dense: true,
          contentPadding: EdgeInsets.zero,
          activeColor: neon,
          title: Text(title, style: const TextStyle(color: Colors.white, fontSize: 13)),
          value: value,
          groupValue: current,
          onChanged: (v) { if (v != null) { change(v); setSheet(() {}); setState(() {}); } },
        );
        return SafeArea(child: SizedBox(
          height: MediaQuery.of(context).size.height * .88,
          child: Column(children: [
            Padding(padding: const EdgeInsets.all(14), child: Row(children: [
              const Icon(Icons.tune, color: neon),
              const SizedBox(width: 8),
              const Expanded(child: Text('شروط الفحص', style: TextStyle(color: Colors.white, fontSize: 21, fontWeight: FontWeight.bold))),
              IconButton(onPressed: () => Navigator.pop(sheetContext), icon: const Icon(Icons.close, color: Colors.white)),
            ])),
            Expanded(child: ListView(padding: const EdgeInsets.symmetric(horizontal: 12), children: [
              section('1. أزواج التداول', Column(children: [
                choice('جميع الأزواج', 'all', pairMode, (v) => pairMode=v),
                choice('أزواج USDT فقط', 'usdt', pairMode, (v) => pairMode=v),
                choice('اختيار زوج محدد', 'custom', pairMode, (v) => pairMode=v),
                if (pairMode == 'custom') TextField(controller: symbolController, textCapitalization: TextCapitalization.characters, style: const TextStyle(color: Colors.white), decoration: const InputDecoration(labelText: 'مثال: BTCUSDT', labelStyle: TextStyle(color: Colors.white70)), onChanged: (v) { customSymbol=v; }),
              ]), Icons.currency_exchange),
              section('2. سعر العملة (USDT)', Column(children: [
                choice('أقل من أو يساوي 1 USDT', 1.0, maxPrice, (v) => maxPrice=v),
                choice('أقل من أو يساوي 2 USDT', 2.0, maxPrice, (v) => maxPrice=v),
                choice('بدون حد للسعر', null, maxPrice, (v) => maxPrice=v),
                const Divider(color: Colors.white24),
                TextField(controller: customPriceController, keyboardType: const TextInputType.numberWithOptions(decimal: true), style: const TextStyle(color: Colors.white), decoration: const InputDecoration(labelText: 'قيمة مخصصة (USDT)', labelStyle: TextStyle(color: Colors.white70)), onChanged: (v) { final n=double.tryParse(v); if(n!=null && n>0){maxPrice=n; setSheet((){}); setState((){});} }),
              ]), Icons.attach_money),
              section('3. حجم التداول خلال 24 ساعة', Column(children: [
                for (final v in <double>[500000, 1000000, 5000000, 10000000])
                  choice('≥ ${_volumeText(v)}', v, minVolume, (value) => minVolume=value),
                TextField(controller: customVolumeController, keyboardType: TextInputType.number, style: const TextStyle(color: Colors.white), decoration: const InputDecoration(labelText: 'الحد الأدنى المخصص لحجم التداول (USDT)', labelStyle: TextStyle(color: Colors.white70)), onChanged: (v) { final n=double.tryParse(v); if(n!=null && n>=0){minVolume=n; setSheet((){}); setState((){});} }),
              ]), Icons.bar_chart),
              section('4. تحليل مناطق الطلب (Order Block)', Column(children: [
                choice('تحليل الفريمين 1D + 4H', 'both', analysisMode, (v) => analysisMode=v),
                choice('تحليل يومي فقط (1D)', '1d', analysisMode, (v) { analysisMode=v; proximityTarget='1d'; }),
                choice('تحليل أربع ساعات فقط (4H)', '4h', analysisMode, (v) { analysisMode=v; proximityTarget='4h'; }),
                const Padding(padding: EdgeInsets.only(top: 6), child: Text('يعتمد الفحص اليومي على Bullish OB الأحدث وفق خوارزمية ICT الحالية، ويستبعد المناطق المكسورة.', style: TextStyle(color: Colors.white70, fontSize: 12))),
              ]), Icons.show_chart),
              section('5. مسافة الاقتراب من المنطقة', Column(children: [
                for (final p in <double?>[1,3,5,10,15,20,null])
                  choice(p == null ? 'بدون شرط اقتراب' : 'مسافة ${p.toStringAsFixed(0)}% أو أقل', p, proximityPercent, (v) => proximityPercent=v),
                TextField(controller: customDistanceController, keyboardType: const TextInputType.numberWithOptions(decimal: true), style: const TextStyle(color: Colors.white), decoration: const InputDecoration(labelText: 'تحديد مسافة مخصصة (%)', labelStyle: TextStyle(color: Colors.white70)), onChanged: (v) { final n=double.tryParse(v); if(n!=null && n>0){proximityPercent=n; setSheet((){}); setState((){});} }),
              ]), Icons.radar),
              section('6. منطقة الاقتراب', Column(children: [
                choice('منطقة OB اليومية (1D)', '1d', proximityTarget, (v) => proximityTarget=v),
                choice('منطقة OB أربع ساعات (4H)', '4h', proximityTarget, (v) => proximityTarget=v),
                choice('المنطقتان معاً (1D + 4H)', 'both', proximityTarget, (v) => proximityTarget=v),
              ]), Icons.place),
            ])),
            Padding(padding: const EdgeInsets.all(12), child: Row(children: [
              Expanded(child: OutlinedButton.icon(
                onPressed: () { setSheet(() { pairMode='usdt'; customSymbol=''; maxPrice=1; minVolume=500000; analysisMode='both'; proximityPercent=5; proximityTarget='1d'; customPriceController.text=''; customVolumeController.text=''; symbolController.text=''; customDistanceController.text=''; }); setState((){}); },
                icon: const Icon(Icons.refresh), label: const Text('إعادة تعيين'),
                style: OutlinedButton.styleFrom(foregroundColor: neon, side: const BorderSide(color: neon)),
              )),
              const SizedBox(width: 8),
              Expanded(child: ElevatedButton.icon(
                onPressed: () { setState(() {}); Navigator.pop(sheetContext); },
                icon: const Icon(Icons.check), label: const Text('اعتماد الشروط'),
                style: ElevatedButton.styleFrom(backgroundColor: neon, foregroundColor: Colors.black),
              )),
            ])),
          ]),
        ));
      }),
    ).whenComplete(() { customPriceController.dispose(); customVolumeController.dispose(); symbolController.dispose(); });
  }

  Widget homeView() => ListView(padding: const EdgeInsets.fromLTRB(8, 6, 8, 14), children: [
    panel(Row(children: [
      const Icon(Icons.track_changes, color: neon, size: 36),
      const SizedBox(width: 8),
      const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Smart Alert Hunter V2', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 19)),
        Text('Find the Best Opportunities', style: TextStyle(color: Colors.white70, fontSize: 10)),
      ])),
      IconButton(onPressed: () => setState(() => selectedTab=3), icon: const Icon(Icons.notifications_active, color: neon)),
      IconButton(onPressed: () => setState(() => selectedTab=5), icon: const Icon(Icons.settings, color: neon)),
    ])),
    panel(Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 18, horizontal: 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(17),
        gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF064B24), Color(0xFF00170A), Color(0xFF00331A)]),
        border: Border.all(color: neon.withOpacity(.85), width: 1.2),
      ),
      child: Column(children: [
        const Text('اكتشف العملات الواعدة', textAlign: TextAlign.center, style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 23)),
        const SizedBox(height: 3),
        const Text('بأدق المعايير وتحليل مناطق الطلب', textAlign: TextAlign.center, style: TextStyle(color: Colors.yellow, fontWeight: FontWeight.bold, fontSize: 14)),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
          decoration: BoxDecoration(color: const Color(0xFF063E1D), borderRadius: BorderRadius.circular(24), border: Border.all(color: neon)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(loading || analyzing ? Icons.radar : Icons.check_circle, color: neon, size: 19),
            const SizedBox(width: 7),
            Text(loading ? 'جارٍ جلب أزواج Binance...' : analyzing ? 'جارٍ تحليل مناطق OB...' : 'جاهز للفحص', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ]),
        ),
      ]),
    )),
    Row(children: [
      _metric(coins.length.toString(), 'زوج تم فحصه', Icons.bar_chart),
      _metric(displayedCoins.length.toString(), 'فرصة مميزة', Icons.verified),
      _metric(obZones1D.values.where(isValidZone).length.toString(), 'منطقة OB 1D', Icons.calendar_month),
      _metric(obZones4H.values.where(isValidZone).length.toString(), 'منطقة OB 4H', Icons.analytics),
    ]),
    if (analyzing) Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Row(children: [
        Expanded(child: ClipRRect(borderRadius: BorderRadius.circular(8), child: LinearProgressIndicator(value: analysisProgress == 0 ? 0.01 : analysisProgress, minHeight: 5, color: neon, backgroundColor: Colors.white12))),
        const SizedBox(width: 7),
        Text('${(analysisProgress * 100).ceil().clamp(1, 100)}%', style: const TextStyle(color: neon, fontSize: 10, fontWeight: FontWeight.bold)),
      ]),
    ),
    panel(Column(children: [
      Row(children: [
        const Icon(Icons.list_alt, color: neon, size: 22),
        const SizedBox(width: 7),
        const Expanded(child: Text('ملخص النتائج', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 17))),
        TextButton(onPressed: hasAnalysisRun ? () => setState(() => selectedTab=2) : null, child: const Text('عرض الكل')),
      ]),
      if (displayedCoins.isEmpty)
        const Padding(padding: EdgeInsets.all(10), child: Text('لا توجد نتائج بعد. ابدأ فحص السوق لعرض العملات المطابقة.', textAlign: TextAlign.center, style: TextStyle(color: Colors.white70)))
      else ...displayedCoins.take(3).map((coin) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(children: [
          Expanded(flex: 3, child: Text(coin.symbol, textDirection: TextDirection.ltr, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold))),
          Expanded(flex: 2, child: Text(coin.price.toString(), textAlign: TextAlign.center, style: const TextStyle(color: Colors.white))),
          Expanded(flex: 2, child: Text(_volumeText(coin.volume), textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 11))),
          Expanded(flex: 2, child: Text('${nearestValidDistance(coin.symbol)?.toStringAsFixed(2) ?? '--'}%', textAlign: TextAlign.end, style: const TextStyle(color: neon, fontWeight: FontWeight.bold))),
        ]),
      )),
    ])),
    panel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Icon(Icons.tune, color: neon),
        const SizedBox(width: 7),
        const Expanded(child: Text('ملخص الشروط الحالية', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold))),
        IconButton(onPressed: _openConditions, icon: const Icon(Icons.edit, color: neon)),
      ]),
      Text(_conditionsSummary(), textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, height: 1.5, fontSize: 12)),
    ])),
    SizedBox(
      width: double.infinity,
      child: ElevatedButton.icon(
        onPressed: loading || analyzing ? null : runFullScan,
        icon: const Icon(Icons.search, size: 23),
        label: Text(loading ? 'جارٍ جلب الأزواج...' : analyzing ? 'جارٍ تحليل مناطق OB...' : 'بدء فحص السوق الآن', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
        style: ElevatedButton.styleFrom(backgroundColor: neon, foregroundColor: Colors.black, padding: const EdgeInsets.symmetric(vertical: 16), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15))),
      ),
    ),
    const SizedBox(height: 4),
    OutlinedButton.icon(
      onPressed: _openConditions,
      icon: const Icon(Icons.settings),
      label: const Text('شروط الفحص'),
      style: OutlinedButton.styleFrom(foregroundColor: neon, side: const BorderSide(color: neon)),
    ),
    panel(Row(children: [
      const Icon(Icons.access_time, color: neon),
      const SizedBox(width: 8),
      Expanded(child: Text('آخر فحص: ${lastScanAt?.toLocal().toString().substring(0,16) ?? 'لم يتم الفحص بعد'}', style: const TextStyle(color: Colors.white70, fontSize: 11))),
      if (loading || analyzing) const SizedBox(width: 17, height: 17, child: CircularProgressIndicator(strokeWidth: 2, color: neon)),
    ])),
    panel(Text(status, style: const TextStyle(color: Colors.white70, fontSize: 12))),
    const Text('⚠ التطبيق لا ينفذ الصفقات ولا يضمن الأرباح', textAlign: TextAlign.center, style: TextStyle(color: Colors.amber, fontWeight: FontWeight.bold, fontSize: 11)),
  ]);

  Widget conditionsView() => ListView(padding: const EdgeInsets.all(8), children: [
    panel(const Text('شروط الفحص', style: TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.bold))),
    panel(Text(_conditionsSummary(), style: const TextStyle(color: Colors.white))),
    ElevatedButton.icon(onPressed: _openConditions, icon: const Icon(Icons.tune), label: const Text('تعديل شروط الفحص')),
    ElevatedButton(onPressed: () => setState(() => selectedTab=0), child: const Text('العودة إلى الرئيسية')),
  ]);

  Widget resultsView() => Column(children: [
    Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(4, 2, 10, 2),
      child: Row(children: [
        IconButton(
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
          padding: EdgeInsets.zero,
          onPressed: () => setState(() => selectedTab = 0),
          icon: const Icon(Icons.arrow_back, color: neon, size: 22),
          tooltip: 'العودة إلى الرئيسية',
        ),
        const SizedBox(width: 5),
        const Text('نتائج الفحص', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 17)),
        const Spacer(),
        if (loading || analyzing)
          const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: neon)),
      ]),
    ),
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: [
          for (final f in [('1d','OB يومي 1D'),('4h','OB أربع ساعات 4H'),('both','الفريمين معاً')])
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 5),
              child: ChoiceChip(
                label: Text(f.$2),
                selected: resultFilter == f.$1,
                selectedColor: neon,
                backgroundColor: const Color(0xFF042511),
                labelStyle: TextStyle(color: resultFilter == f.$1 ? Colors.black : Colors.white),
                onSelected: (_) => setState(() => resultFilter = f.$1),
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
        ]),
      ),
    ),
    Expanded(
      child: filteredCoins.isEmpty
          ? Center(child: Text(hasAnalysisRun ? 'لا توجد نتائج ضمن هذا الاختيار' : 'لا توجد نتائج بعد', style: const TextStyle(color: Colors.white70)))
          : ListView.builder(
              padding: const EdgeInsets.only(bottom: 4),
              itemCount: filteredCoins.length,
              itemBuilder: (context, index) => _coinCard(filteredCoins[index], index),
            ),
    ),
  ]);

  Widget infoView(String title, IconData icon, String message) => ListView(children: [
    panel(Row(children: [Icon(icon, color: neon), const SizedBox(width: 8), Text(title, style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold))])),
    panel(Text(message, style: const TextStyle(color: Colors.white70))),
  ]);

  Widget alertsView() => ListView(padding: const EdgeInsets.all(8), children: [
    panel(const Text('التنبيهات', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 21))),
    if (!hasAnalysisRun || displayedCoins.isEmpty)
      panel(const Text('لا توجد تنبيهات حالياً. نفّذ فحصاً جديداً أولاً.', style: TextStyle(color: Colors.white70)))
    else ...displayedCoins.where((c) => (nearestValidDistance(c.symbol) ?? 999) <= 5).map((c) => panel(Row(children: [
      const Icon(Icons.notifications_active, color: Colors.amber),
      const SizedBox(width: 8),
      Expanded(child: Text(c.symbol + ' قريب من منطقة OB بنسبة ' + (nearestValidDistance(c.symbol) ?? 0).toStringAsFixed(2) + '%', style: const TextStyle(color: Colors.white))),
    ]))),
    panel(const Text('هذه تنبيهات ناتجة عن آخر فحص فقط؛ لا توجد مراقبة مستمرة في الخلفية.', style: TextStyle(color: Colors.amber))),
  ]);

  List<Map<String, dynamic>> get filteredReportHistory {
    final now = DateTime.now();
    return scanHistory.where((record) {
      final raw = record['scannedAt'] as String?;
      final date = raw == null ? null : DateTime.tryParse(raw);
      if (reportPeriodFilter != 'all' && date != null) {
        final days = reportPeriodFilter == '7d' ? 7 : 30;
        if (now.difference(date).inDays > days) return false;
      }
      if (reportSearch.trim().isNotEmpty) {
        final coinsInRecord = (record['coins'] as List<dynamic>? ?? []);
        final query = reportSearch.trim().toUpperCase();
        if (!coinsInRecord.any((item) => (item as Map<String, dynamic>)['symbol'].toString().toUpperCase().contains(query))) return false;
      }
      return true;
    }).toList();
  }

  List<Coin> get filteredReportCoins {
    final query = reportSearch.trim().toUpperCase();
    return displayedCoins.where((coin) {
      if (query.isNotEmpty && !coin.symbol.toUpperCase().contains(query)) return false;
      if (reportFrameFilter == '1d' && !isValidZone(obZones1D[coin.symbol])) return false;
      if (reportFrameFilter == '4h' && !isValidZone(obZones4H[coin.symbol])) return false;
      if (reportFrameFilter == 'both' && !(isValidZone(obZones1D[coin.symbol]) && isValidZone(obZones4H[coin.symbol]))) return false;
      return true;
    }).toList();
  }

  Future<void> _copyReportCsv() async {
    final rows = <String>['Symbol,Price,Volume24hUSDT,OB1D_Low,OB1D_High,OB1D_DistancePercent,OB4H_Low,OB4H_High,OB4H_DistancePercent'];
    for (final coin in filteredReportCoins) {
      final d = obZones1D[coin.symbol];
      final h = obZones4H[coin.symbol];
      rows.add([
        coin.symbol, coin.price, coin.volume,
        d?.low ?? '', d?.high ?? '', d?.distance ?? '',
        h?.low ?? '', h?.high ?? '', h?.distance ?? '',
      ].join(','));
    }
    await Clipboard.setData(ClipboardData(text: rows.join('\n')));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم نسخ التقرير بصيغة CSV')));
  }

  Widget reportsView() => ListView(padding: const EdgeInsets.all(8), children: [
    panel(const Text('التقارير', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 21))),
    TextField(
      style: const TextStyle(color: Colors.white),
      decoration: InputDecoration(
        hintText: 'ابحث عن عملة مثل BTCUSDT', hintStyle: const TextStyle(color: Colors.white54),
        prefixIcon: const Icon(Icons.search, color: neon), filled: true, fillColor: const Color(0xFF042511),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
      onChanged: (value) => setState(() => reportSearch = value),
    ),
    const SizedBox(height: 7),
    Wrap(spacing: 6, children: [
      for (final f in [('all','كل الفريمات'),('1d','1D'),('4h','4H'),('both','الفريمين')])
        ChoiceChip(label: Text(f.$2), selected: reportFrameFilter == f.$1, onSelected: (_) => setState(() => reportFrameFilter=f.$1), selectedColor: neon, backgroundColor: const Color(0xFF042511), labelStyle: TextStyle(color: reportFrameFilter == f.$1 ? Colors.black : Colors.white), visualDensity: VisualDensity.compact),
    ]),
    Wrap(spacing: 6, children: [
      for (final p in [('all','كل الفترات'),('7d','7 أيام'),('30d','30 يوماً')])
        ChoiceChip(label: Text(p.$2), selected: reportPeriodFilter == p.$1, onSelected: (_) => setState(() => reportPeriodFilter=p.$1), selectedColor: neon, backgroundColor: const Color(0xFF042511), labelStyle: TextStyle(color: reportPeriodFilter == p.$1 ? Colors.black : Colors.white), visualDensity: VisualDensity.compact),
    ]),
    panel(Row(children: [
      Expanded(child: _reportMetric('الأزواج المفحوصة', coins.length.toString())),
      Expanded(child: _reportMetric('OB 1D', obZones1D.values.where(isValidZone).length.toString())),
      Expanded(child: _reportMetric('OB 4H', obZones4H.values.where(isValidZone).length.toString())),
    ])),
    panel(Row(children: [
      Expanded(child: _reportMetric('عملات ب OB صالح', displayedCoins.length.toString())),
      Expanded(child: _reportMetric('عمليات الفحص المحفوظة', scanHistory.length.toString())),
    ])),
    panel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('مقارنة الفريمين', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
      Text('1D: ${obZones1D.values.where(isValidZone).length} منطقة صالحة   |   4H: ${obZones4H.values.where(isValidZone).length} منطقة صالحة', style: const TextStyle(color: Colors.white70)),
    ])),
    panel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('سجل تفاعل السعر ونسبة النجاح', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
      const SizedBox(height: 4),
      const Text('لا نحسب نسبة نجاح حالياً: يلزم تسجيل لمس المنطقة ثم تأكيد صعودي على 1H. المناطق غير المختبرة لا تُحسب نجاحاً أو فشلاً.', style: TextStyle(color: Colors.white70)),
    ])),
    panel(const Text('سجل التنبيهات: مؤجل حسب الاتفاق؛ لم يتم تفعيل Firebase أو إشعارات الخلفية في هذه المرحلة.', style: TextStyle(color: Colors.amber))),
    Row(children: [
      Expanded(child: ElevatedButton.icon(onPressed: filteredReportCoins.isEmpty ? null : _copyReportCsv, icon: const Icon(Icons.file_download), label: const Text('نسخ CSV'), style: ElevatedButton.styleFrom(backgroundColor: neon, foregroundColor: Colors.black))),
    ]),
    panel(const Text('نتائج الفحص الحالية', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold))),
    if (filteredReportCoins.isEmpty) const Text('لا توجد عملات تطابق البحث والفلاتر.', style: TextStyle(color: Colors.white70))
    else ...filteredReportCoins.take(50).map((c) => panel(Text('${c.symbol} | ${c.price} | ${_volumeText(c.volume)} | OB 1D: ${obZones1D[c.symbol]?.distance.toStringAsFixed(2) ?? '--'}% | OB 4H: ${obZones4H[c.symbol]?.distance.toStringAsFixed(2) ?? '--'}%', style: const TextStyle(color: Colors.white)))),
    panel(const Text('سجل الفحوصات السابقة', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold))),
    if (filteredReportHistory.isEmpty) const Text('لا توجد فحوصات محفوظة ضمن هذه الفترة.', style: TextStyle(color: Colors.white70))
    else ...filteredReportHistory.map((record) => panel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(record['scannedAt']?.toString() ?? 'وقت غير معروف', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
      Text('الأزواج: ${record['totalPairs']} | OB 1D: ${record['valid1D']} | OB 4H: ${record['valid4H']} | العملات الصالحة: ${record['validCoins']}', style: const TextStyle(color: Colors.white70)),
    ]))),
  ]);

  Widget _reportMetric(String title, String value) => Column(children: [
    Text(value, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 20)),
    Text(title, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 11)),
  ]);

  Widget settingsView() => ListView(padding: const EdgeInsets.all(8), children: [
    panel(const Text('الإعدادات', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 21))),
    panel(const ListTile(leading: Icon(Icons.language, color: neon), title: Text('لغة التطبيق', style: TextStyle(color: Colors.white)), subtitle: Text('العربية', style: TextStyle(color: Colors.white70)))),
    panel(const ListTile(leading: Icon(Icons.sync, color: neon), title: Text('مصدر بيانات السوق', style: TextStyle(color: Colors.white)), subtitle: Text('Binance Spot API', style: TextStyle(color: Colors.white70)))),
    panel(const ListTile(leading: Icon(Icons.info_outline, color: neon), title: Text('Smart Alert Hunter V2', style: TextStyle(color: Colors.white)), subtitle: Text('نسخة تجريبية — لا تنفذ صفقات ولا تضمن الأرباح', style: TextStyle(color: Colors.white70)))),
  ]);

  @override
  Widget build(BuildContext context) {
    final pages = [
      homeView(),
      conditionsView(),
      resultsView(),
      alertsView(),
      reportsView(),
      settingsView(),
    ];
    return Directionality(textDirection: TextDirection.rtl, child: Scaffold(
      backgroundColor: const Color(0xFF001006),
      appBar: (selectedTab == 0 || selectedTab == 2) ? null : AppBar(title: const Text('Smart Alert Hunter V2'), backgroundColor: const Color(0xFF00220D), foregroundColor: Colors.white),
      body: IndexedStack(index: selectedTab, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: selectedTab == 3 ? 0 : selectedTab == 4 ? 1 : (selectedTab == 0 || selectedTab == 1 || selectedTab == 2) ? 2 : 3,
        onDestinationSelected: (value) => setState(() => selectedTab = [3, 4, 0, 5][value]),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.notifications), label: 'التنبيهات'),
          NavigationDestination(icon: Icon(Icons.bar_chart), label: 'التقارير'),
          NavigationDestination(icon: Icon(Icons.home), label: 'الرئيسية'),
          NavigationDestination(icon: Icon(Icons.settings), label: 'الإعدادات'),
        ],
      ),
    ));
  }
}
