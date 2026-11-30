import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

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
  bool loading = false;
  bool analyzing = false;
  bool hasAnalysisRun = false;
  int selectedTab = 0;
  DateTime? lastScanAt;
  static const Color neon = Color(0xFF39FF14);
  Future<void> runFullScan() async { await scan(); if (mounted && coins.isNotEmpty) { await analyzeOrderBlocks(); if (mounted) setState(() { lastScanAt = DateTime.now(); selectedTab = 2; }); } }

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
      if (!analyzedSymbols.contains(coin.symbol)) {
        return false;
      }

      return isValidZone(obZones1D[coin.symbol]) ||
          isValidZone(obZones4H[coin.symbol]);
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

  // =====================================================
  // فحص السوق - الشروط الأصلية دون تغيير
  // =====================================================

  Future<void> scan() async {
    setState(() {
      loading = true;
      hasAnalysisRun = false;
      obZones1D.clear();
      obZones4H.clear();
      analyzedSymbols.clear();
      status = 'جارٍ الاتصال بـ Binance...';
    });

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

        if (price > 0 &&
            price <= 1 &&
            volume >= 500000) {
          found.add(
            Coin(symbol, price, volume),
          );
        }
      }

      found.sort(
        (a, b) => b.volume.compareTo(a.volume),
      );

      if (!mounted) return;

      setState(() {
        coins = found;
        status =
            'تم الفحص: ${found.length} زوجاً يطابق شروط السعر والسيولة';
      });
    } catch (e) {
      if (!mounted) return;

      setState(() {
        status = 'تعذر الفحص: $e';
      });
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
              analyzeCoin(coin, '1d'),
              analyzeCoin(coin, '4h'),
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
    margin: const EdgeInsets.all(8), padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(color: const Color(0xFF042511), borderRadius: BorderRadius.circular(18), border: Border.all(color: neon)),
    child: child,
  );

  Widget homeView() => ListView(padding: const EdgeInsets.all(8), children: [
    panel(const Text('Smart Alert Hunter V2', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 22))),
    panel(const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('اكتشف العملات الواعدة', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 24)),
      Text('بأدق المعايير وأسرع التنبيهات', style: TextStyle(color: Colors.yellow, fontWeight: FontWeight.bold)),
    ])),
    panel(const Text('ملخص شروط الفحص: أزواج USDT | السعر ≤ 1 USDT | حجم التداول ≥ 500K | تحليل OB 1D + 4H', style: TextStyle(color: Colors.white))),
    Row(children: [
      Expanded(child: ElevatedButton.icon(onPressed: () => setState(() => selectedTab=1), icon: const Icon(Icons.tune), label: const Text('شروط الفحص'))),
      const SizedBox(width: 8),
      Expanded(child: ElevatedButton.icon(onPressed: loading || analyzing ? null : runFullScan, icon: const Icon(Icons.search), label: const Text('بدء الفحص الآن'))),
    ]),
    panel(Row(children: [
      Expanded(child: Text('الأزواج: ' + coins.length.toString(), style: const TextStyle(color: Colors.white))),
      Expanded(child: Text('العملات الصالحة: ' + displayedCoins.length.toString(), style: const TextStyle(color: Colors.white))),
    ])),
    panel(Text('آخر فحص: ' + (lastScanAt?.toString() ?? 'لم يتم الفحص بعد'), style: const TextStyle(color: Colors.white))),
    if (loading || analyzing) const LinearProgressIndicator(),
    panel(Text(status, style: const TextStyle(color: Colors.white70))),
    const Text('أحدث النتائج', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
    ...displayedCoins.take(3).map((c) => panel(Text(c.symbol + '  ' + c.price.toString(), style: const TextStyle(color: Colors.white)))),
    ElevatedButton.icon(onPressed: hasAnalysisRun ? () => setState(() => selectedTab=2) : null, icon: const Icon(Icons.history), label: const Text('عرض آخر نتائج الفحص')),
    const Text('⚠️ التطبيق لا ينفذ الصفقات ولا يضمن الأرباح', textAlign: TextAlign.center, style: TextStyle(color: Colors.amber)),
  ]);

  Widget conditionsView() => ListView(padding: const EdgeInsets.all(8), children: [
    panel(const Text('شروط الفحص', style: TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.bold))),
    panel(const Text('• أزواج Binance Spot / USDT فقط\n• السعر لا يتجاوز 1 USDT\n• حجم تداول 24 ساعة لا يقل عن 500,000 USDT\n• تحليل ICT Bullish OB على 1D و4H\n• ترتيب النتائج من الأقرب إلى الأبعد', style: TextStyle(color: Colors.white, height: 1.8))),
    ElevatedButton(onPressed: () => setState(() => selectedTab=0), child: const Text('اعتماد الشروط')),
  ]);

  Widget resultsView() => Column(children: [
    panel(const Text('نتائج الفحص', style: TextStyle(color: Colors.white, fontSize: 21, fontWeight: FontWeight.bold))),
    Expanded(child: displayedCoins.isEmpty ? const Center(child: Text('لا توجد نتائج بعد', style: TextStyle(color: Colors.white70))) : ListView.builder(
      itemCount: displayedCoins.length,
      itemBuilder: (context, index) {
        final c=displayedCoins[index];
        return Card(color: const Color(0xFF042511), child: ListTile(
          leading: CircleAvatar(backgroundColor: neon, child: Text((index+1).toString(), style: const TextStyle(color: Colors.black))),
          title: Text(c.symbol, textDirection: TextDirection.ltr, style: const TextStyle(color: Colors.white)),
          subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('حجم 24 ساعة: ' + c.volume.toStringAsFixed(0), style: const TextStyle(color: Colors.white70)),
            buildZoneInfo('1D', obZones1D[c.symbol], Colors.green),
            buildZoneInfo('4H', obZones4H[c.symbol], Colors.blue),
          ]),
          trailing: Text(c.price.toString(), style: const TextStyle(color: Colors.white)),
        ));
      },
    )),
  ]);

  Widget infoView(String title, IconData icon, String message) => ListView(children: [
    panel(Row(children: [Icon(icon, color: neon), const SizedBox(width: 8), Text(title, style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold))])),
    panel(Text(message, style: const TextStyle(color: Colors.white70))),
  ]);

  @override
  Widget build(BuildContext context) {
    final pages = [
      homeView(),
      conditionsView(),
      resultsView(),
      infoView('التنبيهات', Icons.notifications, 'ستظهر هنا تنبيهات اقتراب السعر من مناطق OB.'),
      infoView('التقارير', Icons.bar_chart, 'إجمالي الأزواج المفحوصة: ' + coins.length.toString()),
      infoView('الإعدادات', Icons.settings, 'لغة التطبيق: العربية\nالإصدار: Smart Alert Hunter V2'),
    ];
    return Directionality(textDirection: TextDirection.rtl, child: Scaffold(
      backgroundColor: const Color(0xFF001006),
      appBar: AppBar(title: const Text('Smart Alert Hunter V2'), backgroundColor: const Color(0xFF00220D), foregroundColor: Colors.white),
      body: IndexedStack(index: selectedTab, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: selectedTab,
        onDestinationSelected: (value) => setState(() => selectedTab=value),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.home), label: 'الرئيسية'),
          NavigationDestination(icon: Icon(Icons.tune), label: 'الشروط'),
          NavigationDestination(icon: Icon(Icons.analytics), label: 'النتائج'),
          NavigationDestination(icon: Icon(Icons.notifications), label: 'التنبيهات'),
          NavigationDestination(icon: Icon(Icons.bar_chart), label: 'التقارير'),
          NavigationDestination(icon: Icon(Icons.settings), label: 'الإعدادات'),
        ],
      ),
    ));
  }
 => Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          appBar: AppBar(
            title: const Text('Smart Alert Hunter V2'),
          ),

          body: Padding(
            padding: const EdgeInsets.all(16),

            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [

                // الشروط: قائمة قابلة للفتح والإغلاق
                Card(
                  margin: EdgeInsets.zero,

                  child: Theme(
                    data: Theme.of(context).copyWith(
                      dividerColor: Colors.transparent,
                    ),

                    child: ExpansionTile(
                      initiallyExpanded: false,

                      tilePadding:
                          const EdgeInsets.symmetric(
                        horizontal: 14,
                      ),

                      childrenPadding:
                          const EdgeInsets.fromLTRB(
                        14,
                        0,
                        14,
                        12,
                      ),

                      leading: const Icon(Icons.tune),

                      title: const Text(
                        'شروط الفحص',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                        ),
                      ),

                      subtitle: const Text(
                        'اضغط لعرض الشروط وإخفائها',
                        style: TextStyle(fontSize: 11),
                      ),

                      children: const [
                        Align(
                          alignment: Alignment.centerRight,

                          child: Column(
                            crossAxisAlignment:
                                CrossAxisAlignment.start,

                            children: [
                              Text(
                                'ماسح Binance Spot - ICT',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                ),
                              ),

                              Text(
                                '• أزواج USDT فقط\n'
                                '• السعر لا يتجاوز 1 USDT\n'
                                '• حجم تداول 24 ساعة لا يقل عن 500,000 USDT\n'
                                '• اكتشاف ICT Bullish OB على 1D\n'
                                '• اكتشاف ICT Bullish OB على 4H\n'
                                '• Swing Lookback = 10\n'
                                '• Use Candle Body = true\n'
                                '• أحدث منطقة OB فقط\n'
                                '• لا يوجد فلتر EMA\n'
                                '• تمييز المناطق المكسورة Breaker\n'
                                'هذه قائمة تصفية وتحليل أولي وليست إشارة شراء.',

                                style: TextStyle(height: 1.6),
                              ),

                              SizedBox(height: 8),

                              Wrap(
                                spacing: 16,
                                runSpacing: 6,

                                children: [
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.circle,
                                        color: Colors.green,
                                        size: 12,
                                      ),
                                      SizedBox(width: 5),
                                      Text('1D - يومي'),
                                    ],
                                  ),

                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.circle,
                                        color: Colors.blue,
                                        size: 12,
                                      ),
                                      SizedBox(width: 5),
                                      Text('4H - أربع ساعات'),
                                    ],
                                  ),

                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.circle,
                                        color: Colors.orange,
                                        size: 12,
                                      ),
                                      SizedBox(width: 5),
                                      Text('Breaker - منطقة مكسورة'),
                                    ],
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

                const SizedBox(height: 10),

                FilledButton.icon(
                  onPressed:
                      loading || analyzing ? null : scan,

                  icon: const Icon(Icons.refresh),

                  label: Text(
                    loading
                        ? 'جارٍ الفحص...'
                        : 'فحص السوق الآن',
                  ),
                ),

                const SizedBox(height: 8),

                OutlinedButton.icon(
                  onPressed:
                      coins.isEmpty || loading || analyzing
                          ? null
                          : analyzeOrderBlocks,

                  icon: const Icon(
                    Icons.analytics_outlined,
                  ),

                  label: Text(
                    analyzing
                        ? 'جارٍ تحليل ICT OB...'
                        : 'تحليل مناطق ICT OB 1D + 4H',
                  ),
                ),

                const SizedBox(height: 10),

                if (analyzing)
                  const LinearProgressIndicator(),

                const SizedBox(height: 8),

                Text(
                  status,
                  textAlign: TextAlign.center,
                ),

                const SizedBox(height: 8),

                Expanded(
                  child: displayedCoins.isEmpty
                      ? Center(
                          child: Text(
                            hasAnalysisRun
                                ? (analyzing
                                    ? 'جارٍ التحليل... ستظهر العملات الصالحة فقط'
                                    : 'لا توجد عملات لديها ICT OB صالح على 1D أو 4H')
                                : 'لا توجد نتائج معروضة حالياً',

                            textAlign: TextAlign.center,
                          ),
                        )

                      : ListView.separated(
                          itemCount: displayedCoins.length,

                          separatorBuilder: (_, __) =>
                              const Divider(height: 1),

                          itemBuilder: (context, index) {
                            final c = displayedCoins[index];

                            final zone1D =
                                obZones1D[c.symbol];

                            final zone4H =
                                obZones4H[c.symbol];

                            final nearest =
                                nearestValidDistance(c.symbol);

                            return ListTile(
                              title: Text(
                                c.symbol,
                                textDirection:
                                    TextDirection.ltr,

                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                ),
                              ),

                              subtitle: Column(
                                crossAxisAlignment:
                                    CrossAxisAlignment.start,

                                children: [
                                  Text(
                                    'حجم 24 ساعة: '
                                    '${c.volume.toStringAsFixed(0)} USDT',
                                  ),

                                  if (nearest != null)
                                    Text(
                                      'أقرب منطقة OB: '
                                      '${nearest.toStringAsFixed(2)}%',

                                      style: const TextStyle(
                                        color: Colors.teal,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),

                                  buildZoneInfo(
                                    '1D',
                                    zone1D,
                                    Colors.green,
                                  ),

                                  buildZoneInfo(
                                    '4H',
                                    zone4H,
                                    Colors.blue,
                                  ),
                                ],
                              ),

                              trailing: Text(
                                c.price.toStringAsFixed(6),
                                textDirection:
                                    TextDirection.ltr,

                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            );
                          },
                        ),
                ),

                const Text(
                  'تنبيه: لا ينفذ التطبيق صفقات ولا يضمن الربح. '
                  'تحقق من التحليل قبل اتخاذ أي قرار.',

                  textAlign: TextAlign.center,

                  style: TextStyle(
                    fontSize: 11,
                    color: Colors.grey,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
}