import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:arabic_font/arabic_font.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'notification_service.dart';
import 'cloud_sync_service.dart';
import 'ict_ob_algorithm.dart';
import 'strategy_engine.dart';

final ValueNotifier<ThemeMode> appThemeMode = ValueNotifier(ThemeMode.dark);
final ValueNotifier<String> appFontLanguage = ValueNotifier<String>('ar');
const Color conditionAccent = Color(0xFF249B55);

// Stablecoin base assets are excluded from every USDT-pair scan and alert path.
const Set<String> stablecoinBaseAssets = <String>{
  'U', 'USDT', 'USDC', 'BUSD', 'FDUSD', 'TUSD', 'USDP', 'DAI', 'USDE',
  'USDS', 'USDD', 'PYUSD', 'USD1', 'UST', 'USTC', 'BFUSD', 'RLUSD',
  'EURI', 'AEUR', 'EURC', 'EURT', 'GUSD', 'SUSD', 'LUSD', 'FRAX',
  'MIM', 'USDX', 'USDK', 'USDN', 'USN', 'USDJ', 'XUSD', 'USDB',
  'USDL', 'USDF', 'USD0', 'USDA', 'USYC', 'USDTB',
};

bool isStablecoinSymbol(String symbol) {
  final normalized = symbol.trim().toUpperCase();
  if (!normalized.endsWith('USDT') || normalized.length <= 4) return false;
  final baseAsset = normalized.substring(0, normalized.length - 4);
  return stablecoinBaseAssets.contains(baseAsset);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Show the app immediately. Optional Firebase setup must never block
  // construction of the home screen or leave the user on a blank screen.
  runApp(const SmartAlertApp());

  // Initialize push notifications and cloud sync after the UI has started.
  Future<void>(() async {
    try {
      await PushNotificationService.initialize()
          .timeout(const Duration(seconds: 15));
    } catch (error, stackTrace) {
      debugPrint('Push setup timed out or failed: $error');
      debugPrintStack(stackTrace: stackTrace);
    }

    try {
      await FirebaseCloudSyncService.initialize()
          .timeout(const Duration(seconds: 15));
    } catch (error, stackTrace) {
      debugPrint('Cloud sync setup timed out or failed: $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  });
}

class SmartAlertApp extends StatelessWidget {
  const SmartAlertApp({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ThemeMode>(
        valueListenable: appThemeMode,
        builder: (context, mode, _) => MaterialApp(
          debugShowCheckedModeBanner: false,
          title: 'Smart Alert Hunter',
          theme: ThemeData(colorSchemeSeed: Colors.green, brightness: Brightness.light, useMaterial3: true),
          darkTheme: ThemeData(colorSchemeSeed: Colors.green, brightness: Brightness.dark, useMaterial3: true),
          themeMode: mode,
          home: ValueListenableBuilder<String>(
            valueListenable: appFontLanguage,
            builder: (context, language, _) => DefaultTextStyle(
              style: language == 'ar'
                  ? ArabicTextStyle(arabicFont: ArabicFont.dubai)
                  : GoogleFonts.nunito(),
              child: const ScannerPage(),
            ),
          ),
        ),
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
  final StrategyEvaluation? strategyEvaluation;

  CoinAnalysisResult(this.symbol, this.dailyZone, this.fourHourZone,
      {this.strategyEvaluation});
}

class ScannerPage extends StatefulWidget {
  const ScannerPage({super.key});

  @override
  State<ScannerPage> createState() => _ScannerPageState();
}

class _ScannerPageState extends State<ScannerPage> with WidgetsBindingObserver {

  // Reuse one HTTP client so repeated Binance requests can reuse keep-alive
  // connections instead of opening a new connection for every timeframe.
  final http.Client _httpClient = http.Client();
  final ScrollController _resultsScrollController = ScrollController();

// Prefer Binance's public market-data mirror, with the main API as fallback.
  Future<http.Response> _binanceGet(
    String path, [
    Map<String, String>? queryParameters,
  ]) async {
    Object? lastError;
    for (final host in const ['data-api.binance.vision', 'api.binance.com']) {
      try {
        final response = await _httpClient.get(
          Uri.https(host, path, queryParameters),
        ).timeout(const Duration(seconds: 12));
        if (response.statusCode == 200) return response;
        lastError = Exception('Binance $host response: ${response.statusCode}');
      } catch (error) {
        lastError = error;
      }
    }
    throw Exception('Binance endpoints unavailable: $lastError');
  }

  String appLanguage = 'ar';
  bool darkMode = true;
  String appearanceMode = 'system';
  bool continuousObMonitoringEnabled = false;
  final Set<String> enabledAlertSymbols = <String>{};
  final Map<String, bool> strategyEnabled = <String, bool>{
    'ob1d': true, 'ob4h': true, 'fvg': false, 'ema': false,
    'rsi': false, 'volume': false, 'liquiditySweep': false, 'mss': false,
  };
  final Map<String, Set<String>> strategyTimeframes = <String, Set<String>>{
    'fvg': <String>{'1h'}, 'ema': <String>{'4h'}, 'rsi': <String>{'1h'},
    'volume': <String>{'1h'}, 'liquiditySweep': <String>{'1h'}, 'mss': <String>{'1h'},
  };
  String strategyMode = 'points';
  int rsiPeriod = 14;
  double volumeMultiplier = 1.5;
  final Map<String, StrategyEvaluation> strategyEvaluations = <String, StrategyEvaluation>{};
  final Set<String> expandedStrategySymbols = <String>{};


  String _tr(String ar, String fr, String en) =>
      appLanguage == 'fr' ? fr : appLanguage == 'en' ? en : ar;

  String _label(String value) {
    const translations = <String, List<String>>{
      '1. أزواج التداول': ['1. Paires de trading', '1. Trading pairs'],
      '2. سعر العملة (USDT)': ['2. Prix de la monnaie (USDT)', '2. Coin price (USDT)'],
      '3. حجم التداول خلال 24 ساعة': ['3. Volume sur 24 heures', '3. 24-hour trading volume'],
      '4. تحليل مناطق الطلب (Order Block)': ['4. Analyse des zones de demande (Order Block)', '4. Demand zone analysis (Order Block)'],
      '5. مسافة الاقتراب من المنطقة': ['5. Distance jusqu’à la zone', '5. Distance to the zone'],
      '6. منطقة الاقتراب': ['6. Zone de proximité', '6. Proximity zone'],
      'جميع الأزواج': ['Toutes les paires', 'All pairs'],
      'أزواج USDT فقط': ['Paires USDT uniquement', 'USDT pairs only'],
      'اختيار زوج محدد': ['Choisir une paire', 'Choose a specific pair'],
      'أقل من أو يساوي 1 USDT': ['Inférieur ou égal à 1 USDT', 'Less than or equal to 1 USDT'],
      'أقل من أو يساوي 2 USDT': ['Inférieur ou égal à 2 USDT', 'Less than or equal to 2 USDT'],
      'بدون حد للسعر': ['Sans limite de prix', 'No price limit'],
      'بدون حد أدنى': ['Aucun minimum', 'No minimum'],
      'مثال: BTCUSDT': ['Exemple : BTCUSDT', 'Example: BTCUSDT'],
      'بدون شرط اقتراب': ['Sans condition de proximité', 'No proximity condition'],
      'منطقة OB اليومية (1D)': ['Zone OB journalière (1D)', 'Daily OB zone (1D)'],
      'منطقة OB أربع ساعات (4H)': ['Zone OB de 4 heures (4H)', '4-hour OB zone (4H)'],
      'اعتماد الشروط': ['Appliquer les conditions', 'Apply conditions'],
      'مسافة 1D': ['Distance 1D', '1D distance'],
      'مسافة 4H': ['Distance 4H', '4H distance'],
      'العملة': ['Paire', 'Pair'],
      'السعر الحالي': ['Prix actuel', 'Current price'],
      'السعر العلوي': ['Prix supérieur', 'Upper price'],
      'السعر السفلي': ['Prix inférieur', 'Lower price'],
      'حجم 24 ساعة': ['Volume 24 h', '24h volume'],
      'آخر فحص': ['Dernière analyse', 'Last scan'],
      'تقدم تحليل الأزواج': ['Progression de l’analyse des paires', 'Pair analysis progress'],
      'زوج مفحوص': ['Paires filtrées', 'Pairs filtered'],
      'إجمالي مناطق OB': ['Total des zones OB', 'Total OB zones'],
      'بدون حد أعلى': ['Sans limite supérieure', 'No upper limit'],
      'تحليل الفريمين 1D + 4H': ['Analyser les deux unités 1D + 4H', 'Analyze both timeframes 1D + 4H'],
      'تحليل يومي فقط (1D)': ['Journalier uniquement (1D)', 'Daily only (1D)'],
      'تحليل أربع ساعات فقط (4H)': ['4 heures uniquement (4H)', '4 hours only (4H)'],
      'المنطقتان معاً (1D + 4H)': ['Les deux zones (1D + 4H)', 'Both zones (1D + 4H)'],
    };
    final translated = translations[value];
    if (translated == null) return value;
    return appLanguage == 'fr' ? translated[0] : appLanguage == 'en' ? translated[1] : value;
  }

  Color get pageBackground {
    final base = darkMode ? const Color(0xFF101218) : const Color(0xFFF3F5F4);
    final tint = _pageAccentForTab();
    return Color.lerp(base, tint, darkMode ? .105 : .075)!;
  }
  // Text hierarchy is consistent across Arabic, French and English.
  // Light mode uses black/charcoal; dark mode uses white/light grey.
  Color get primaryText => darkMode ? const Color(0xFFFFFFFF) : const Color(0xFF171717);
  Color get secondaryText => darkMode ? const Color(0xFFC4C4C4) : const Color(0xFF505050);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _restoreInitialData();
    openAlertsFromNotification.addListener(_handleNotificationNavigation);
    notificationSymbolToCopy.addListener(_handleNotificationSymbolCopy);
    _restoreNotificationHistory();
  }

  Future<void> _restoreInitialData() async {
    await _restoreSavedScan();
    await _restorePreferences();
  }

  void _handleNotificationNavigation() {
    if (!mounted || openAlertsFromNotification.value != 3) return;
    _navigateToTab(3);
    openAlertsFromNotification.value = null;
    _restoreNotificationHistory();
  }

  void _handleNotificationSymbolCopy() {
    final symbol = notificationSymbolToCopy.value;
    if (!mounted || symbol == null || symbol.isEmpty) return;
    notificationSymbolToCopy.value = null;
    _copyNotificationSymbol(symbol);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    openAlertsFromNotification.removeListener(_handleNotificationNavigation);
    notificationSymbolToCopy.removeListener(_handleNotificationSymbolCopy);
    _httpClient.close();
    _resultsScrollController.dispose();
    super.dispose();
  }

  Future<void> _restorePreferences() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      appLanguage = prefs.getString('smart_alert_language') ?? 'ar';
      appFontLanguage.value = appLanguage;
      appearanceMode = prefs.getString('smart_alert_appearance_mode') ?? 'system';
      darkMode = appearanceMode == 'system'
          ? WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark
          : appearanceMode == 'dark';
      continuousObMonitoringEnabled = prefs.getBool('smart_alert_continuous_ob_monitoring') ?? false;
      for (final key in strategyEnabled.keys.toList()) {
        strategyEnabled[key] = prefs.getBool('smart_alert_strategy_$key') ?? strategyEnabled[key]!;
      }
      strategyMode = prefs.getString('smart_alert_strategy_mode') ?? strategyMode;
      rsiPeriod = (prefs.getInt('smart_alert_rsi_period') ?? 14).clamp(2, 50).toInt();
      volumeMultiplier = (prefs.getDouble('smart_alert_volume_multiplier') ?? 1.5).clamp(1.0, 10.0).toDouble();
      final savedTimeframes = prefs.getString('smart_alert_strategy_timeframes');
      if (savedTimeframes != null) {
        try {
          final decoded = jsonDecode(savedTimeframes) as Map<String, dynamic>;
          for (final entry in decoded.entries) {
            if (strategyTimeframes.containsKey(entry.key) && entry.value is List) {
              final frames = (entry.value as List).map((value) => value.toString())
                  .where((value) => const ['15m', '1h', '4h', '1d'].contains(value)).toSet();
              if (frames.isNotEmpty) strategyTimeframes[entry.key] = frames;
            }
          }
        } catch (_) {}
      }
      enabledAlertSymbols
        ..clear()
        ..addAll((prefs.getStringList('smart_alert_enabled_symbols') ?? <String>[])
            .where((symbol) => !isStablecoinSymbol(symbol)));
      appThemeMode.value = appearanceMode == 'system' ? ThemeMode.system : darkMode ? ThemeMode.dark : ThemeMode.light;
    });
    await _syncCloudSettings();
  }

  Future<void> _syncCloudSettings() async {
    await FirebaseCloudSyncService.syncSettings(
      continuousMonitoringEnabled: continuousObMonitoringEnabled,
      enabledSymbols: enabledAlertSymbols.where((symbol) => !isStablecoinSymbol(symbol)).toList(),
      filters: <String, dynamic>{
        'pairMode': pairMode,
        'customSymbol': customSymbol,
        'maxPrice': maxPrice,
        'minVolume': minVolume,
        'analysisMode': analysisMode,
        'proximityPercent': proximityPercent,
        'proximityTarget': proximityTarget,
        'strategyEnabled': Map<String, bool>.from(strategyEnabled),
        'strategyTimeframes': strategyTimeframes.map((key, value) => MapEntry(key, value.toList())),
        'strategyMode': strategyMode,
        'rsiPeriod': rsiPeriod,
        'volumeMultiplier': volumeMultiplier,
      },
    );
  }

  Future<void> _saveStrategyPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    for (final entry in strategyEnabled.entries) {
      await prefs.setBool('smart_alert_strategy_${entry.key}', entry.value);
    }
    await prefs.setString('smart_alert_strategy_mode', strategyMode);
    await prefs.setInt('smart_alert_rsi_period', rsiPeriod);
    await prefs.setDouble('smart_alert_volume_multiplier', volumeMultiplier);
    await prefs.setString('smart_alert_strategy_timeframes',
      jsonEncode(strategyTimeframes.map((key, value) => MapEntry(key, value.toList()))));
    await _syncCloudSettings();
  }

  Future<void> _setLanguage(String value) async {
    setState(() => appLanguage = value);
    appFontLanguage.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('smart_alert_language', value);
  }

  Future<void> _toggleCoinAlert(String symbol) async {
    if (isStablecoinSymbol(symbol)) return;
    setState(() {
      if (!enabledAlertSymbols.add(symbol)) enabledAlertSymbols.remove(symbol);
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('smart_alert_enabled_symbols', enabledAlertSymbols.toList());
    await _syncCloudSettings();
  }

  Future<void> _setContinuousObMonitoring(bool value) async {
    setState(() => continuousObMonitoringEnabled = value);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('smart_alert_continuous_ob_monitoring', value);
    await _syncCloudSettings();
  }

  @override
  void didChangePlatformBrightness() {
    if (appearanceMode != 'system' || !mounted) return;
    setState(() => darkMode = WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark);
  }

  Future<void> _setAppearanceMode(String value) async {
    appearanceMode = value;
    final systemDark = WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark;
    setState(() => darkMode = value == 'system' ? systemDark : value == 'dark');
    appThemeMode.value = value == 'system' ? ThemeMode.system : value == 'dark' ? ThemeMode.dark : ThemeMode.light;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('smart_alert_appearance_mode', value);
    await prefs.setBool('smart_alert_dark_mode', darkMode);
  }

  void _chooseAppearanceMode() {
    showModalBottomSheet(
      context: context,
      backgroundColor: darkMode ? const Color(0xFF001B0B) : Colors.white,
      builder: (sheetContext) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(title: Text(_tr('مظهر التطبيق','Apparence','App appearance'), style: TextStyle(color: primaryText, fontWeight: FontWeight.bold))),
        RadioListTile<String>(value: 'system', groupValue: appearanceMode, title: Text(_tr('تلقائي حسب الهاتف','Automatique (téléphone)','Automatic (system)'), style: TextStyle(color: primaryText)), onChanged: (v) { if (v != null) { _setAppearanceMode(v); Navigator.pop(sheetContext); } }),
        RadioListTile<String>(value: 'light', groupValue: appearanceMode, title: Text(_tr('فاتح','Clair','Light'), style: TextStyle(color: primaryText)), onChanged: (v) { if (v != null) { _setAppearanceMode(v); Navigator.pop(sheetContext); } }),
        RadioListTile<String>(value: 'dark', groupValue: appearanceMode, title: Text(_tr('داكن','Sombre','Dark'), style: TextStyle(color: primaryText)), onChanged: (v) { if (v != null) { _setAppearanceMode(v); Navigator.pop(sheetContext); } }),
      ])),
    );
  }

  Future<void> _setDarkMode(bool value) async {
    setState(() => darkMode = value);
    appThemeMode.value = value ? ThemeMode.dark : ThemeMode.light;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('smart_alert_dark_mode', value);
  }

  void _chooseLanguage() {
    showModalBottomSheet(
      context: context,
      backgroundColor: darkMode ? const Color(0xFF001B0B) : Colors.white,
      builder: (sheetContext) => SafeArea(child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(title: Text(_tr('اختر لغة التطبيق','Choisir la langue','Choose app language'), style: TextStyle(color: primaryText, fontWeight: FontWeight.bold))),
          for (final item in [('ar','العربية','🇩🇿'),('fr','Français','🇫🇷'),('en','English','🇬🇧')])
            RadioListTile<String>(
              value: item.$1,
              groupValue: appLanguage,
              title: Text(item.$3 + '  ' + item.$2, style: TextStyle(color: primaryText)),
              onChanged: (v) { if (v != null) { _setLanguage(v); Navigator.pop(sheetContext); } },
            ),
        ],
      )),
    );
  }

  Future<void> _restoreSavedScan() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedHistory = prefs.getStringList('smart_alert_hunter_scan_history') ?? <String>[];
      final restoredHistory = <Map<String, dynamic>>[];
      for (final entry in savedHistory) {
        try {
          restoredHistory.add(Map<String, dynamic>.from(jsonDecode(entry) as Map));
        } catch (_) {
          // Ignore one damaged history entry without losing the remaining history.
        }
      }
      if (mounted) setState(() => scanHistory = restoredHistory);

      final raw = prefs.getString('smart_alert_hunter_latest_scan');
      if (raw == null) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final restoredCoins = (data['coins'] as List<dynamic>).map((item) {
        final row = item as Map<String, dynamic>;
        return Coin(
          row['symbol'] as String,
          (row['price'] as num).toDouble(),
          (row['volume'] as num).toDouble(),
        );
      }).where((coin) => !isStablecoinSymbol(coin.symbol)).toList();

      Map<String, ObZone?> readZones(String key) {
        final source = data[key] as Map<String, dynamic>? ?? <String, dynamic>{};
        return source.map((symbol, value) {
          if (value == null) return MapEntry(symbol, null);
          final zone = value as Map<String, dynamic>;
          return MapEntry(symbol, ObZone(
            (zone['low'] as num).toDouble(),
            (zone['high'] as num).toDouble(),
            (zone['distance'] as num).toDouble(),
            breaker: zone['breaker'] as bool? ?? false,
          ));
        });
      }

      Map<String, StrategyEvaluation> readStrategyEvaluations() {
        final source = data['strategyEvaluations'] as Map<String, dynamic>? ?? <String, dynamic>{};
        return source.map((symbol, value) {
          final row = value as Map<String, dynamic>;
          final rawSignals = row['signals'] as Map<String, dynamic>? ?? <String, dynamic>{};
          return MapEntry(symbol, StrategyEvaluation(
            signals: rawSignals.map((key, value) => MapEntry(key, value == true)),
            score: (row['score'] as num?)?.toDouble() ?? 0,
            fvgLow: (row['fvgLow'] as num?)?.toDouble(),
            fvgHigh: (row['fvgHigh'] as num?)?.toDouble(),
            fvgDistance: (row['fvgDistance'] as num?)?.toDouble(),
            ema20: (row['ema20'] as num?)?.toDouble(),
            ema50: (row['ema50'] as num?)?.toDouble(),
            ema200: (row['ema200'] as num?)?.toDouble(),
            rsi14: (row['rsi14'] as num?)?.toDouble(),
            volumeRatio: (row['volumeRatio'] as num?)?.toDouble() ?? 0,
          ));
        });
      }

      final restoredDaily = readZones('ob1d');
      final restoredFourHour = readZones('ob4h');
      final restoredAnalyzed = (data['analyzed'] as List<dynamic>? ?? <dynamic>[])
          .cast<String>().toSet();
      final restoredHasAnalysis = data['hasAnalysisRun'] as bool? ?? false;
      final restoredEvaluations = readStrategyEvaluations();

      // Build 206 scans predate the strategy score map. Reconstruct their ICT
      // signals so existing saved OB results remain visible after upgrading.
      if (restoredEvaluations.isEmpty && restoredHasAnalysis) {
        final active = _activeStrategyFlags();
        for (final symbol in restoredAnalyzed) {
          final signals = <String, bool>{
            for (final key in strategyEnabled.keys) key: false,
          };
          signals['ob1d'] = isValidZone(restoredDaily[symbol]);
          signals['ob4h'] = isValidZone(restoredFourHour[symbol]);
          restoredEvaluations[symbol] = StrategyEvaluation(
            signals: signals,
            score: _scoreStrategySignals(signals, active),
          );
        }
      }

      if (!mounted) return;
      setState(() {
        coins = restoredCoins;
        obZones1D
          ..clear()
          ..addAll(restoredDaily);
        obZones4H
          ..clear()
          ..addAll(restoredFourHour);
        strategyEvaluations
          ..clear()
          ..addAll(restoredEvaluations);
        analyzedSymbols
          ..clear()
          ..addAll(restoredAnalyzed);
        hasAnalysisRun = restoredHasAnalysis;
        final time = data['lastScanAt'] as String?;
        lastScanAt = time == null ? null : DateTime.tryParse(time);
        status = _tr(
          'تم استرجاع آخر نتائج الفحص المحفوظة',
          'Derniers résultats d’analyse restaurés',
          'Restored the latest saved scan results',
        );
        pairMode = data['pairMode'] as String? ?? pairMode;
        customSymbol = data['customSymbol'] as String? ?? customSymbol;
        maxPrice = (data['maxPrice'] as num?)?.toDouble();
        if (data.containsKey('minVolume')) {
          minVolume = (data['minVolume'] as num?)?.toDouble();
        }
        analysisMode = data['analysisMode'] as String? ?? analysisMode;
        proximityPercent = (data['proximityPercent'] as num?)?.toDouble();
        proximityTarget = data['proximityTarget'] as String? ?? proximityTarget;
      });
      await _syncCloudSettings();
    } catch (_) {
      // Ignore an old or incomplete saved file without blocking the app.
    }
  }

  Future<void> _saveLatestScan() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      Map<String, dynamic> writeZones(Map<String, ObZone?> zones) => zones.map((symbol, zone) => MapEntry(symbol, zone == null ? null : {
        'low': zone.low, 'high': zone.high, 'distance': zone.distance, 'breaker': zone.breaker,
      }));
      Map<String, dynamic> writeStrategyEvaluations() => strategyEvaluations.map((symbol, evaluation) => MapEntry(symbol, {
        'signals': evaluation.signals, 'score': evaluation.score,
        'fvgLow': evaluation.fvgLow, 'fvgHigh': evaluation.fvgHigh,
        'fvgDistance': evaluation.fvgDistance, 'ema20': evaluation.ema20,
        'ema50': evaluation.ema50, 'ema200': evaluation.ema200,
        'rsi14': evaluation.rsi14, 'volumeRatio': evaluation.volumeRatio,
      }));
      await prefs.setString('smart_alert_hunter_latest_scan', jsonEncode({
        'coins': coins.map((c) => {'symbol': c.symbol, 'price': c.price, 'volume': c.volume}).toList(),
        'ob1d': writeZones(obZones1D),
        'ob4h': writeZones(obZones4H),
        'strategyEvaluations': writeStrategyEvaluations(),
        'strategyEnabled': Map<String, bool>.from(strategyEnabled),
        'strategyTimeframes': strategyTimeframes.map((key, value) => MapEntry(key, value.toList())),
        'strategyMode': strategyMode,
        'rsiPeriod': rsiPeriod,
        'volumeMultiplier': volumeMultiplier,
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
      final snapshot = <String, dynamic>{
        'scannedAt': lastScanAt?.toIso8601String(),
        'totalPairs': coins.length,
        'valid1D': obZones1D.values.where(isValidZone).length,
        'valid4H': obZones4H.values.where(isValidZone).length,
        'validCoins': displayedCoins.length,
        'strategyMode': strategyMode,
        'strategyEnabled': Map<String, bool>.from(strategyEnabled),
        'strategySignalCounts': <String, int>{
          for (final key in strategyEnabled.keys)
            key: strategyEvaluations.values.where((evaluation) => evaluation.signals[key] == true).length,
        },
        'averageScore': displayedCoins.isEmpty ? 0.0 :
          displayedCoins.map((coin) => strategyEvaluations[coin.symbol]?.score ?? 0).reduce((a, b) => a + b) / displayedCoins.length,
        'coins': displayedCoins.take(100).map((coin) {
          final daily = obZones1D[coin.symbol];
          final four = obZones4H[coin.symbol];
          Map<String, dynamic>? zoneData(ObZone? zone) => zone == null ? null : {
            'low': zone.low, 'high': zone.high, 'distance': zone.distance, 'breaker': zone.breaker,
          };
          return {
            'symbol': coin.symbol,
            'price': coin.price,
            'volume': coin.volume,
            'ob1d': zoneData(daily),
            'ob4h': zoneData(four),
            'strategy': strategyEvaluations[coin.symbol] == null ? null : {
              'signals': strategyEvaluations[coin.symbol]!.signals,
              'score': strategyEvaluations[coin.symbol]!.score,
              'fvgLow': strategyEvaluations[coin.symbol]!.fvgLow,
              'fvgHigh': strategyEvaluations[coin.symbol]!.fvgHigh,
              'fvgDistance': strategyEvaluations[coin.symbol]!.fvgDistance,
            },
          };
        }).toList(),
      };
      // لا نحفظ عمليتي فحص متتاليتين بنفس الطابع الزمني.
      if (history.isEmpty || history.first != jsonEncode(snapshot)) {
        history.insert(0, jsonEncode(snapshot));
      }
      if (history.length > 30) history.removeRange(30, history.length);
      await prefs.setStringList('smart_alert_hunter_scan_history', history);
      scanHistory = history.map((entry) => Map<String, dynamic>.from(jsonDecode(entry) as Map)).toList();
      if (mounted) setState(() {});
      await _syncCloudSettings();
    } catch (_) {
      // لا نوقف الفحص إذا تعذر الحفظ المحلي أو مزامنة Firebase.
    }
  }
  bool loading = false;
  bool analyzing = false;
  bool hasAnalysisRun = false;
  int selectedTab = 0;
  final List<int> _tabHistory = <int>[];
  bool _stopRequested = false;

  void _navigateToTab(int tab) {
    if (tab == selectedTab) return;
    setState(() {
      _tabHistory.add(selectedTab);
      selectedTab = tab;
    });
  }

  void _goBackToPreviousTab() {
    if (_tabHistory.isNotEmpty) {
      setState(() => selectedTab = _tabHistory.removeLast());
    } else if (selectedTab != 0) {
      setState(() => selectedTab = 0);
    }
  }

  Future<bool> _handleSystemBack() async {
    if (_tabHistory.isNotEmpty || selectedTab != 0) {
      _goBackToPreviousTab();
      return false;
    }
    return true;
  }

  void _requestStopScan() {
    if (!loading && !analyzing) return;
    setState(() {
      _stopRequested = true;
      status = _tr('جارٍ إيقاف الفحص...','Arrêt de l’analyse...','Stopping scan...');
    });
  }
  String resultFilter = 'all';
  String reportSearch = '';
  String reportFrameFilter = 'all';
  String reportPeriodFilter = 'all';
  String alertSearch = '';
  String notificationSearch = '';
  List<Map<String, dynamic>> scanHistory = <Map<String, dynamic>>[];

  List<Coin> get alertCoins {
    final query = alertSearch.trim().toUpperCase();
    final matches = displayedCoins.where((coin) {
      final distance = nearestValidDistance(coin.symbol);
      return distance != null && distance <= 5 &&
          (query.isEmpty || coin.symbol.toUpperCase().contains(query));
    }).toList();
    matches.sort((a, b) =>
        (nearestValidDistance(a.symbol) ?? double.infinity)
            .compareTo(nearestValidDistance(b.symbol) ?? double.infinity));
    return matches;
  }

  List<Map<String, dynamic>> get filteredNotificationHistory {
    final query = notificationSearch.trim().toUpperCase();
    if (query.isEmpty) return notificationHistory;
    return notificationHistory.where((item) {
      final symbol = (item['symbol'] ?? '').toString().toUpperCase();
      final title = (item['title'] ?? '').toString().toUpperCase();
      final body = (item['body'] ?? '').toString().toUpperCase();
      return symbol.contains(query) || title.contains(query) || body.contains(query);
    }).toList();
  }

  String _formatScanTime(DateTime date) {
    final local = date.toLocal();
    return '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')} ${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  }

  double? _distanceForFilter(Coin coin) {
    final active = _activeStrategyFlags();
    final hasOb = active['ob1d'] == true || active['ob4h'] == true;
    final daily = obZones1D[coin.symbol];
    final four = obZones4H[coin.symbol];
    if (resultFilter == '1d') return isValidZone(daily) ? daily!.distance : null;
    if (resultFilter == '4h') return isValidZone(four) ? four!.distance : null;
    if (resultFilter == 'both') {
      if (!isValidZone(daily) || !isValidZone(four)) return null;
      return (daily!.distance + four!.distance) / 2;
    }
    if (hasOb) return nearestValidDistance(coin.symbol) ?? strategyEvaluations[coin.symbol]?.fvgDistance;
    return strategyEvaluations[coin.symbol]?.fvgDistance;
  }

  List<Coin> get filteredCoins {
    final active = _activeStrategyFlags();
    final hasOb = active['ob1d'] == true || active['ob4h'] == true;
    if (!hasOb || resultFilter == 'all') return List<Coin>.from(displayedCoins);
    if (resultFilter == '1d' && active['ob1d'] != true) return List<Coin>.from(displayedCoins);
    if (resultFilter == '4h' && active['ob4h'] != true) return List<Coin>.from(displayedCoins);
    if (resultFilter == 'both' &&
        !(active['ob1d'] == true && active['ob4h'] == true)) {
      return List<Coin>.from(displayedCoins);
    }
    final result = displayedCoins.where((coin) {
      final daily = isValidZone(obZones1D[coin.symbol]);
      final four = isValidZone(obZones4H[coin.symbol]);
      if (resultFilter == '1d') return daily;
      if (resultFilter == '4h') return four;
      if (resultFilter == 'both') return daily && four;
      return daily || four;
    }).toList();
    result.sort((a, b) =>
        (_distanceForFilter(a) ?? double.infinity)
            .compareTo(_distanceForFilter(b) ?? double.infinity));
    return result;
  }
  DateTime? lastScanAt;
  static const Color neon = Color(0xFF249B55);
  // شروط الفحص التي يختارها المستخدم من نافذة الشروط
  String pairMode = 'usdt';
  String customSymbol = '';
  double? maxPrice = 2.0;
  double? minVolume = 500000;
  String analysisMode = 'both'; // both, 1d, 4h
  double? proximityPercent = 5.0;
  String proximityTarget = '1d'; // 1d, 4h, both
  bool showAllPairs = false;

  Future<void> runFullScan() async {
    if (loading || analyzing) return;
    _stopRequested = false;
    final ok = await scan();
    if (!ok || !mounted || coins.isEmpty || _stopRequested) return;
    await analyzeOrderBlocks();
    if (mounted && !_stopRequested) {
      lastScanAt = DateTime.now();
      _navigateToTab(2);
    }
  }

  String status = '';

  List<Coin> coins = [];

  final Map<String, ObZone?> obZones1D = {};
  final Map<String, ObZone?> obZones4H = {};
  final Set<String> analyzedSymbols = {};

  double get analysisProgress => coins.isEmpty
      ? 0.0
      : (analyzedSymbols.length / coins.length).clamp(0.0, 1.0).toDouble();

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
    if (!hasAnalysisRun) return List<Coin>.from(coins);
    final active = _activeStrategyFlags();
    final anyActive = active.values.any((value) => value);
    if (!anyActive) return <Coin>[];

    final hasOptional = active.entries.any((entry) =>
      entry.key != 'ob1d' && entry.key != 'ob4h' && entry.value);

    final result = coins.where((coin) {
      if (isStablecoinSymbol(coin.symbol) || !analyzedSymbols.contains(coin.symbol)) return false;
      final evaluation = strategyEvaluations[coin.symbol];
      if (evaluation == null) return false;
      if (strategyMode == 'strict') {
        return StrategyEngine.passesMode(evaluation.signals, active, 'strict');
      }
      if (!hasOptional) {
        // Keep the legacy ICT OB result rule unchanged when no optional
        // indicator is selected.
        return (active['ob1d'] == true && isValidZone(obZones1D[coin.symbol])) ||
            (active['ob4h'] == true && isValidZone(obZones4H[coin.symbol]));
      }
      return active.entries.any((entry) =>
        entry.value && evaluation.signals[entry.key] == true);
    }).toList();

    result.sort((a, b) {
      if (hasOptional) {
        final scoreCompare = (strategyEvaluations[b.symbol]?.score ?? 0)
            .compareTo(strategyEvaluations[a.symbol]?.score ?? 0);
        if (scoreCompare != 0) return scoreCompare;
      }
      final distanceA = nearestValidDistance(a.symbol) ??
          strategyEvaluations[a.symbol]?.fvgDistance ?? double.infinity;
      final distanceB = nearestValidDistance(b.symbol) ??
          strategyEvaluations[b.symbol]?.fvgDistance ?? double.infinity;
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
    if (loading || analyzing) return false;
    setState(() { loading = true; status = _tr('جارٍ الاتصال بـ Binance...','Connexion à Binance...','Connecting to Binance...'); });

    try {
      // Fetch the official Spot listing rules and 24h ticker together.
      // This keeps the strict current-listing validation without making the
      // ticker wait for a separate exchangeInfo round trip.
      final marketResponses = await Future.wait<http.Response>([
        _binanceGet('/api/v3/exchangeInfo'),
        _binanceGet('/api/v3/ticker/24hr'),
      ]);
      final exchangeInfoResponse = marketResponses[0];
      final response = marketResponses[1];
      if (exchangeInfoResponse.statusCode != 200) {
        throw Exception('Unable to verify current Binance Spot listings');
      }
      final exchangeInfo = jsonDecode(exchangeInfoResponse.body) as Map<String, dynamic>;
      final exchangeSymbols = (exchangeInfo['symbols'] as List<dynamic>)
          .whereType<Map<String, dynamic>>()
          .where((pair) =>
              pair['status'] == 'TRADING' &&
              pair['isSpotTradingAllowed'] == true &&
              (pair['quoteAsset']?.toString().toUpperCase() == 'USDT') &&
              (pair['symbol']?.toString().endsWith('USDT') ?? false))
          .map((pair) => pair['symbol'].toString().toUpperCase())
          .toSet();

      if (response.statusCode != 200) {
        throw Exception(
          _tr('استجابة Binance: ${response.statusCode}','Réponse Binance : ${response.statusCode}','Binance response: ${response.statusCode}'),
        );
      }

      if (_stopRequested) return false;
      final data =
          jsonDecode(response.body) as List<dynamic>;

      final found = <Coin>[];

      for (final item in data) {
        final row = item as Map<String, dynamic>;

        final symbol = row['symbol']?.toString() ?? '';

        if (!symbol.endsWith('USDT') || isStablecoinSymbol(symbol) || !exchangeSymbols.contains(symbol.toUpperCase())) continue;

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
        final volumeAllowed = minVolume == null || volume >= minVolume!;
        if (price > 0 && pairAllowed && priceAllowed && volumeAllowed) {
          found.add(Coin(symbol, price, volume));
        }
      }

      found.sort(
        (a, b) => b.volume.compareTo(a.volume),
      );

      if (!mounted) return false;

      if (_stopRequested) return false;
      setState(() {
        hasAnalysisRun = false;
        obZones1D.clear();
        obZones4H.clear();
        analyzedSymbols.clear();
        coins = found;
        status =
            _tr('تم الفحص: ${found.length} زوجاً يطابق شروط السعر والسيولة','Analyse terminée : ${found.length} paires respectent les critères de prix et de liquidité','Scan complete: ${found.length} pairs match price and liquidity filters');
      });
      return true;
    } catch (e) {
      if (!mounted) return false;

      if (!_stopRequested) setState(() { status = _tr('تعذر الفحص: $e','Échec de l’analyse : $e','Scan failed: $e'); });
      return false;
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
          if (_stopRequested) status = _tr('تم إيقاف الفحص','Analyse arrêtée','Scan stopped');
        });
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
    final result = findBullishObData(
      candles.map((candle) => <String, double>{
        'open': candle.open,
        'high': candle.high,
        'low': candle.low,
        'close': candle.close,
      }).toList(),
      currentPrice,
      swingLookback: swingLookback,
    );
    if (result == null) return null;
    return ObZone(
      result['low'] as double,
      result['high'] as double,
      result['distance'] as double,
      breaker: result['breaker'] as bool,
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
      final response = await _binanceGet(
        '/api/v3/klines',
        {
          'symbol': coin.symbol,
          'interval': interval,
          'limit': '$candleLimit',
        },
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

  Map<String, bool> _activeStrategyFlags() {
    // The per-strategy switches are authoritative. The legacy timeframe
    // selector updates these switches, but never silently overrides them.
    return Map<String, bool>.from(strategyEnabled);
  }

  double _scoreStrategySignals(Map<String, bool> signals, Map<String, bool> active) {
    var available = 0.0;
    var earned = 0.0;
    for (final entry in StrategyEngine.weights.entries) {
      if (active[entry.key] == true) {
        available += entry.value;
        if (signals[entry.key] == true) earned += entry.value;
      }
    }
    return available == 0 ? 0 : (earned / available) * 100;
  }

  Future<List<StrategyBar>> _loadStrategyBars(Coin coin, String interval) async {
    try {
      final response = await _binanceGet('/api/v3/klines', {
        'symbol': coin.symbol, 'interval': interval, 'limit': '$candleLimit',
      });
      if (response.statusCode != 200) return <StrategyBar>[];
      final rows = jsonDecode(response.body) as List<dynamic>;
      // Exclude Binance's currently forming candle from optional confirmations.
      final closedRows = rows.length > 1 ? rows.take(rows.length - 1) : rows;
      return closedRows.map((row) => StrategyBar(
        open: double.tryParse(row[1].toString()) ?? 0,
        high: double.tryParse(row[2].toString()) ?? 0,
        low: double.tryParse(row[3].toString()) ?? 0,
        close: double.tryParse(row[4].toString()) ?? 0,
        volume: double.tryParse(row[5].toString()) ?? 0,
      )).where((bar) => bar.open > 0 && bar.high > 0 && bar.low > 0 && bar.close > 0).toList();
    } catch (_) {
      return <StrategyBar>[];
    }
  }

  Future<CoinAnalysisResult> _analyzeCoinWithStrategies(Coin coin) async {
    final active = _activeStrategyFlags();
    final zones = await Future.wait<ObZone?>([
      active['ob1d'] == true ? analyzeCoin(coin, '1d') : Future.value(null),
      active['ob4h'] == true ? analyzeCoin(coin, '4h') : Future.value(null),
    ]);
    final daily = zones[0];
    final fourHour = zones[1];
    final signals = <String, bool>{for (final key in active.keys) key: false};
    if (active['ob1d'] == true) signals['ob1d'] = isValidZone(daily);
    if (active['ob4h'] == true) signals['ob4h'] = isValidZone(fourHour);

    final optionalKeys = active.keys.where((key) =>
      key != 'ob1d' && key != 'ob4h' && active[key] == true).toList();
    final selectedFrames = <String>{};
    for (final key in optionalKeys) {
      selectedFrames.addAll(strategyTimeframes[key] ?? <String>{'1h'});
    }

    double? fvgLow;
    double? fvgHigh;
    double? fvgDistance;
    double? ema20;
    double? ema50;
    double? ema200;
    double? rsi14;
    var volumeRatio = 0.0;

    final frameResults = await Future.wait(selectedFrames.map((frame) async {
      final frameKeys = <String, bool>{
        for (final key in optionalKeys)
          if ((strategyTimeframes[key] ?? <String>{'1h'}).contains(frame)) key: true,
      };
      if (frameKeys.isEmpty) return null;
      final bars = await _loadStrategyBars(coin, frame);
      if (bars.isEmpty) return null;
      final evaluation = StrategyEngine.evaluate(
        bars, currentPrice: coin.price, enabled: frameKeys,
        rsiPeriod: rsiPeriod, volumeMultiplier: volumeMultiplier,
      );
      return MapEntry<String, StrategyEvaluation>(frame, evaluation);
    }));

    for (final item in frameResults) {
      if (item == null) continue;
      final evaluation = item.value;
      for (final key in optionalKeys) {
        if (evaluation.signals[key] == true) signals[key] = true;
      }
      if (evaluation.hasFvg &&
          (fvgDistance == null || (evaluation.fvgDistance ?? 999) < fvgDistance)) {
        fvgLow = evaluation.fvgLow;
        fvgHigh = evaluation.fvgHigh;
        fvgDistance = evaluation.fvgDistance;
      }
      ema20 ??= evaluation.ema20;
      ema50 ??= evaluation.ema50;
      ema200 ??= evaluation.ema200;
      rsi14 ??= evaluation.rsi14;
      if (evaluation.volumeRatio > volumeRatio) volumeRatio = evaluation.volumeRatio;
    }

    final result = StrategyEvaluation(
      signals: signals,
      score: _scoreStrategySignals(signals, active),
      fvgLow: fvgLow, fvgHigh: fvgHigh, fvgDistance: fvgDistance,
      ema20: ema20, ema50: ema50, ema200: ema200,
      rsi14: rsi14, volumeRatio: volumeRatio,
    );
    return CoinAnalysisResult(coin.symbol, daily, fourHour, strategyEvaluation: result);
  }

  Future<void> analyzeOrderBlocks() async {
    if (coins.isEmpty || analyzing || _stopRequested) return;
    final active = _activeStrategyFlags();
    if (!active.values.any((value) => value)) {
      setState(() {
        hasAnalysisRun = true;
        strategyEvaluations.clear();
        obZones1D.clear();
        obZones4H.clear();
        analyzedSymbols.clear();
        status = _tr('فعّل استراتيجية واحدة على الأقل لبدء التحليل','Activez au moins une stratégie pour lancer l’analyse','Enable at least one strategy to start analysis');
      });
      return;
    }

    setState(() {
      analyzing = true;
      hasAnalysisRun = true;
      obZones1D.clear();
      obZones4H.clear();
      strategyEvaluations.clear();
      analyzedSymbols.clear();
      status = _tr('جارٍ تحليل الاستراتيجيات المحددة...','Analyse des stratégies sélectionnées...','Analyzing selected strategies...');
    });

    try {
      // Match the earlier responsive scanner behavior: six coins are
      // processed concurrently, but each completed coin updates progress
      // immediately instead of waiting for the slowest coin in the batch.
      // With the default 1D + 4H setup this is at most 12 kline requests.
      const batchSize = 6;
      for (int i = 0; i < coins.length; i += batchSize) {
        if (_stopRequested) break;
        final end = (i + batchSize < coins.length) ? i + batchSize : coins.length;
        final batch = coins.sublist(i, end);

        await Future.wait<void>(batch.map((coin) async {
          final result = await _analyzeCoinWithStrategies(coin);
          if (!mounted || _stopRequested) return;

          setState(() {
            obZones1D[result.symbol] = result.dailyZone;
            obZones4H[result.symbol] = result.fourHourZone;
            if (result.strategyEvaluation != null) {
              strategyEvaluations[result.symbol] = result.strategyEvaluation!;
            }
            analyzedSymbols.add(result.symbol);

            final valid1D = obZones1D.values.where(isValidZone).length;
            final valid4H = obZones4H.values.where(isValidZone).length;
            final validCoins = displayedCoins.length;
            final fvgCount = strategyEvaluations.values.where((item) => item.signals['fvg'] == true).length;
            status = _tr(
              'تم تحليل ' + analyzedSymbols.length.toString() + ' من ' + coins.length.toString() + ' زوجاً | OB 1D: ' + valid1D.toString() + ' | OB 4H: ' + valid4H.toString() + ' | FVG: ' + fvgCount.toString() + ' | النتائج: ' + validCoins.toString(),
              analyzedSymbols.length.toString() + '/' + coins.length.toString() + ' paires | OB 1D : ' + valid1D.toString() + ' | OB 4H : ' + valid4H.toString() + ' | FVG : ' + fvgCount.toString() + ' | Résultats : ' + validCoins.toString(),
              'Analyzed ' + analyzedSymbols.length.toString() + '/' + coins.length.toString() + ' pairs | OB 1D: ' + valid1D.toString() + ' | OB 4H: ' + valid4H.toString() + ' | FVG: ' + fvgCount.toString() + ' | Results: ' + validCoins.toString(),
            );
          });
        }));
        if (!mounted || _stopRequested) break;
      }
    } catch (e) {
      if (!mounted || _stopRequested) return;
      setState(() {
        status = _tr('تعذر التحليل: $e','Échec de l’analyse : $e','Analysis failed: $e');
      });
    } finally {
      if (mounted) {
        setState(() {
          analyzing = false;
          if (_stopRequested) {
            status = _tr('تم إيقاف الفحص عند ' + analyzedSymbols.length.toString() + ' من ' + coins.length.toString() + ' زوجاً','Analyse arrêtée à ' + analyzedSymbols.length.toString() + ' sur ' + coins.length.toString() + ' paires','Scan stopped at ' + analyzedSymbols.length.toString() + ' of ' + coins.length.toString() + ' pairs');
          } else {
            status += displayedCoins.isEmpty
              ? _tr(' | لا توجد نتائج مطابقة للاستراتيجيات المفعلة',' | Aucun résultat pour les stratégies activées',' | No matches for enabled strategies')
              : _tr(' | تم ترتيب النتائج حسب قوة الإشارات والمسافة',' | Résultats classés par force du signal et distance',' | Results ranked by signal strength and distance');
          }
        });
        if (!_stopRequested) {
          lastScanAt = DateTime.now();
          await _saveLatestScan();
        }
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
            _tr('منطقة طلب صالحة وفق شروط ICT','Zone de demande valide selon les critères ICT','Valid demand zone under ICT rules'),
            style: TextStyle(
              color: color,
              fontSize: 12,
            ),
          ),

          Text(
            _tr('البعد عن المنطقة: ','Distance de la zone : ','Distance from zone: ') +
            '\u200E${zone.distance.toStringAsFixed(2)}%',
            style: TextStyle(
              color: color,
            ),
          ),
        ],
      ),
    );
  }



  Widget panel(Widget child) => Container(
    margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: darkMode ? const [Color(0xFF082F1A), Color(0xFF03190D)] : const [Color(0xFFEAF1EB), Color(0xFFDDE8DF)],
      ),
      borderRadius: BorderRadius.circular(24),
      border: Border.all(color: neon.withOpacity(darkMode ? .24 : .30), width: 1),
      boxShadow: [BoxShadow(color: Colors.black.withOpacity(darkMode ? .15 : .045), blurRadius: 12, offset: const Offset(0, 4))],
    ),
    child: child,
  );


  // Coral theme used only by the Alerts Center.
  Widget _alertsPanel(Widget child) => Container(
    margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: darkMode
            ? const [Color(0xFF351820), Color(0xFF1C1015)]
            : const [Color(0xFFFFF0F1), Color(0xFFF7E3E6)],
      ),
      borderRadius: BorderRadius.circular(24),
      border: Border.all(color: const Color(0xFFC94F62).withOpacity(darkMode ? .34 : .38), width: 1),
      boxShadow: [BoxShadow(color: const Color(0xFFC94F62).withOpacity(darkMode ? .09 : .05), blurRadius: 12, offset: const Offset(0, 4))],
    ),
    child: child,
  );

  // Blue report-page frame theme; trading result colors remain independent.
  Widget _reportPanel(Widget child) => Container(
    margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: darkMode
            ? const [Color(0xFF102D43), Color(0xFF071A2A), Color(0xFF0B2438)]
            : const [Color(0xFFE8F5FF), Color(0xFFF8FCFF), Color(0xFFDDEEFF)],
      ),
      borderRadius: BorderRadius.circular(24),
      border: Border.all(color: const Color(0xFF55B6FF).withOpacity(darkMode ? .48 : .55), width: 1.1),
      boxShadow: [BoxShadow(color: const Color(0xFF55B6FF).withOpacity(darkMode ? .09 : .07), blurRadius: 12, offset: const Offset(0, 4))],
    ),
    child: child,
  );

  Widget _metric(String value, String label, IconData icon) => Expanded(
    child: AspectRatio(
      aspectRatio: 1,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 3),
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 3),
        decoration: BoxDecoration(
          color: darkMode ? const Color(0xFF03250F) : const Color(0xFFDCE9DE),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: darkMode ? neon.withOpacity(.75) : const Color(0xFF76B783)),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: darkMode ? neon : const Color(0xFF23843A), size: 20),
            const SizedBox(height: 3),
            Text(value, style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 18)),
            const SizedBox(height: 2),
            Text(label, textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: secondaryText, fontSize: 10, height: 1.1)),
          ],
        ),
      ),
    ),
  );

  String _priceText(double? value) => value == null ? _tr('بدون حد','Sans limite','No limit') : value.toString();
  String _volumeText(double? value) => value == null ? _tr('بدون حد أدنى','Aucun minimum','No minimum') : value >= 1000000 ? '${(value / 1000000).toStringAsFixed(value % 1000000 == 0 ? 0 : 1)}M USDT' : '${value.toStringAsFixed(0)} USDT';

  String _conditionsSummary() {
    final pairs = pairMode == 'all' ? _tr('جميع الأزواج','Toutes les paires','All pairs') : pairMode == 'custom' ? customSymbol : _tr('أزواج USDT','Paires USDT','USDT pairs');
    final timeframe = analysisMode == 'both' ? '1D + 4H' : analysisMode.toUpperCase();
    final target = proximityTarget == '1d' ? _tr('OB يومي 1D','OB journalier 1D','Daily OB 1D') : proximityTarget == '4h' ? _tr('OB أربع ساعات 4H','OB 4 heures 4H','4-hour OB 4H') : _tr('إحدى المنطقتين 1D أو 4H','L’une des deux zones 1D ou 4H','Either 1D or 4H zone');
    final active = _activeStrategyFlags();
    const labels = <String, String>{'ob1d':'OB 1D','ob4h':'OB 4H','fvg':'FVG','ema':'EMA','rsi':'RSI','volume':'Volume','liquiditySweep':'Sweep','mss':'MSS'};
    final selected = active.entries.where((entry) => entry.value).map((entry) => labels[entry.key] ?? entry.key).join(' + ');
    final modeLabel = strategyMode == 'strict' ? 'Strict' : strategyMode == 'hybrid' ? 'Hybrid' : 'Points';
    return '$pairs  •  ${_tr('السعر','Prix','Price')} ≤ ${_priceText(maxPrice)}  •  ${_tr('الحجم','Volume','Volume')} ≥ ${_volumeText(minVolume)}  •  $timeframe  •  $selected ($modeLabel)  •  ${_tr('الاقتراب','Proximity','Proximity')} ${proximityPercent == null ? _tr('بدون شرط','Sans condition','No condition') : '≤ ${proximityPercent}%'} ${_tr('من','de','from')} $target';
  }

  Future<void> _copy(String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(_tr('تم النسخ','Copié','Copied')), duration: const Duration(milliseconds: 800)),
    );
  }

  Widget _copyField(String label, String value, {Color color = Colors.white, double fontSize = 15}) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
    decoration: BoxDecoration(
      color: Colors.transparent,
      border: Border.all(color: color.withOpacity(.85)),
      borderRadius: BorderRadius.circular(14),
    ),
    child: Row(mainAxisSize: MainAxisSize.min, children: [
      Flexible(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(label, style: TextStyle(color: color.withOpacity(.8), fontSize: 9, height: .95)),
        Text(value, textDirection: TextDirection.ltr, style: TextStyle(color: color, fontSize: fontSize, height: .98, fontWeight: FontWeight.bold)),
      ])),
      IconButton(
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
        padding: EdgeInsets.zero,
        onPressed: () => _copy(value),
        icon: Icon(Icons.copy, color: color, size: 16),
      ),
    ]),
  );

  String _compactTradingVolume(double value) {
    String compact(double number) =>
        number.toStringAsFixed(2).replaceFirst(RegExp(r'\\.?0+$'), '');
    if (value >= 1000000) return '${compact(value / 1000000)}M USDT';
    if (value >= 1000) return '${compact(value / 1000)}K USDT';
    return '${value.toStringAsFixed(0)} USDT';
  }

  Widget _zonePriceField(String label, double value, Color tint) => Container(
    width: double.infinity,
    padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 0),
    decoration: BoxDecoration(
      color: Colors.transparent,
      border: Border.all(color: tint.withOpacity(.8)),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Row(children: [
      Expanded(child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
            style: TextStyle(color: secondaryText, fontSize: 8.5, height: .95)),
          FittedBox(fit: BoxFit.scaleDown, child: Text(value.toString(),
            textDirection: TextDirection.ltr,
            style: TextStyle(color: primaryText, fontSize: 11.5, height: .98, fontWeight: FontWeight.bold))),
        ],
      )),
      IconButton(
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints(minWidth: 16, minHeight: 16),
        padding: EdgeInsets.zero,
        onPressed: () => _copy(value.toString()),
        icon: Icon(Icons.copy, color: tint, size: 14),
      ),
    ]),
  );

  Widget _zoneCard(String timeframe, ObZone? zone, Color tint) {
    if (!isValidZone(zone)) return const SizedBox.shrink();
    final z = zone!;
    return Container(
      margin: const EdgeInsets.only(top: 1),
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 0),
      decoration: BoxDecoration(
        color: tint.withOpacity(.10),
        border: Border.all(color: tint.withOpacity(.9)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        Text('ICT Bullish OB $timeframe',
          textAlign: TextAlign.center,
          style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 9.5, height: .95)),
        Row(children: [
          Expanded(child: _zonePriceField(_tr('السعر العلوي','Prix supérieur','Upper price'), z.high, tint)),
          const SizedBox(width: 3),
          Expanded(child: _zonePriceField(_tr('السعر السفلي','Prix inférieur','Lower price'), z.low, tint)),
        ]),
        Align(alignment: Alignment.centerLeft,
          child: Text('${_tr('المسافة','Distance','Distance')}: ‎${z.distance.toStringAsFixed(2)}%',
            textDirection: TextDirection.rtl,
            style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 9, height: .95))),
      ]),
    );
  }

  Widget _strategySummary(Coin coin) {
    final evaluation = strategyEvaluations[coin.symbol];
    if (evaluation == null) return const SizedBox.shrink();
    final active = _activeStrategyFlags();
    const labels = <String, String>{
      'ob1d': 'ICT OB 1D', 'ob4h': 'ICT OB 4H', 'fvg': 'FVG',
      'ema': 'EMA', 'rsi': 'RSI', 'volume': 'Volume',
      'liquiditySweep': 'Liquidity Sweep', 'mss': 'MSS',
    };
    final activeKeys = active.keys.where((key) => active[key] == true).toList();
    final confirmedCount = activeKeys.where((key) => evaluation.signals[key] == true).length;
    final allConfirmed = activeKeys.isNotEmpty && confirmedCount == activeKeys.length;
    final expanded = expandedStrategySymbols.contains(coin.symbol);
    final resultAccent = darkMode ? const Color(0xFF62D8C8) : const Color(0xFF087F73);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 2),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
      decoration: BoxDecoration(
        color: darkMode ? const Color(0xFF211807) : const Color(0xFFFFF5DF),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: resultAccent.withOpacity(darkMode ? .68 : .78)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(_tr('قوة الإشارات','Force des signaux','Signal strength'),
            style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 11, height: .95))),
          Text('${activeKeys.isEmpty ? 0 : evaluation.score.toStringAsFixed(0)}/100  ·  $confirmedCount/${activeKeys.length}',
            style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 11)),
          const SizedBox(width: 2),
          IconButton(
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 22, minHeight: 22),
            padding: EdgeInsets.zero,
            tooltip: expanded ? _tr('إخفاء التفاصيل','Masquer les détails','Hide details')
                : _tr('إظهار التفاصيل','Afficher les détails','Show details'),
            onPressed: () => setState(() {
              if (expanded) { expandedStrategySymbols.remove(coin.symbol); }
              else { expandedStrategySymbols.add(coin.symbol); }
            }),
            icon: Icon(expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
              color: resultAccent, size: 23),
          ),
          if (strategyMode == 'hybrid')
            Icon(allConfirmed ? Icons.verified_rounded : Icons.info_outline,
              color: allConfirmed ? resultAccent : secondaryText, size: 16),
        ]),
        if (expanded) ...[
          if (activeKeys.isEmpty)
            Padding(padding: const EdgeInsets.only(top: 4),
              child: Text(_tr('لا توجد مؤشرات مفعلة حالياً','Aucun indicateur activé','No indicators are currently enabled'),
                style: TextStyle(color: secondaryText, fontSize: 10)))
          else ...[
            const SizedBox(height: 3),
            Wrap(spacing: 3, runSpacing: 1, children: [
              for (final key in activeKeys)
                Chip(
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  labelPadding: const EdgeInsets.symmetric(horizontal: 4),
                  backgroundColor: darkMode ? const Color(0xFF302716) : const Color(0xFFFFF0CF),
                  side: BorderSide(color: resultAccent.withOpacity(.45)),
                  label: Text(labels[key] ?? key, style: TextStyle(fontSize: 9, color: primaryText)),
                  avatar: Icon(evaluation.signals[key] == true ? Icons.check_circle : Icons.radio_button_unchecked,
                    size: 13, color: evaluation.signals[key] == true ? resultAccent : secondaryText),
                ),
            ]),
            if (active['fvg'] == true && evaluation.hasFvg)
              Padding(padding: const EdgeInsets.only(top: 3), child: Text(
                'FVG: ' + (evaluation.fvgLow ?? 0).toString() + ' – ' +
                (evaluation.fvgHigh ?? 0).toString() + '  •  ' +
                (evaluation.fvgDistance ?? 0).toStringAsFixed(2) + '%',
                textDirection: TextDirection.ltr,
                style: TextStyle(color: primaryText, fontSize: 10, fontWeight: FontWeight.bold))),
            if (active['rsi'] == true && evaluation.rsi14 != null)
              Padding(padding: const EdgeInsets.only(top: 2), child: Text('RSI $rsiPeriod: ' + evaluation.rsi14!.toStringAsFixed(1),
                style: TextStyle(color: primaryText, fontSize: 10))),
            if (active['ema'] == true && evaluation.ema20 != null && evaluation.ema50 != null && evaluation.ema200 != null)
              Padding(padding: const EdgeInsets.only(top: 2), child: Text('EMA 20 / 50 / 200: ' +
                evaluation.ema20!.toStringAsFixed(6) + ' / ' + evaluation.ema50!.toStringAsFixed(6) + ' / ' +
                evaluation.ema200!.toStringAsFixed(6), style: TextStyle(color: primaryText, fontSize: 9))),
            if (active['volume'] == true && evaluation.volumeRatio > 0)
              Padding(padding: const EdgeInsets.only(top: 2), child: Text('Volume ratio: ' +
                evaluation.volumeRatio.toStringAsFixed(2) + 'x', style: TextStyle(color: primaryText, fontSize: 10))),
            if (strategyMode == 'hybrid')
              Padding(padding: const EdgeInsets.only(top: 4), child: Text(
                allConfirmed ? _tr('تأكيد جميع الشروط المفعلة','Toutes les conditions actives sont confirmées','All enabled conditions confirmed')
                    : _tr('بعض الشروط المفعلة لم تؤكد بعد','Certaines conditions actives ne sont pas confirmées','Some enabled conditions are not confirmed'),
                style: TextStyle(color: primaryText, fontSize: 10))),
          ],
        ],
      ]),
    );
  }

  Widget _coinCard(Coin coin, int index) {
    final daily = obZones1D[coin.symbol];
    final four = obZones4H[coin.symbol];
    final selectedDistance = _distanceForFilter(coin);
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 0),
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 0),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: darkMode
              ? const [Color(0xFF241B0A), Color(0xFF100D06), Color(0xFF1B1508)]
              : const [Color(0xFFFFF8E8), Color(0xFFFFFDF5), Color(0xFFF5EBD1)],
        ),
        borderRadius: BorderRadius.circular(19),
        border: Border.all(color: const Color(0xFFFFB547).withOpacity(darkMode ? .72 : .78), width: 1.15),
        boxShadow: [BoxShadow(color: const Color(0xFFFFB547).withOpacity(darkMode ? .09 : .08), blurRadius: 8, offset: const Offset(0, 2))],
      ),
      child: Column(children: [
        Row(children: [
          Container(
            width: 27,
            height: 27,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: darkMode ? const Color(0xFF3A2A0D) : const Color(0xFFFFE7AD),
              shape: BoxShape.circle,
              border: Border.all(color: const Color(0xFFFFB547), width: 1.2),
              boxShadow: [BoxShadow(color: const Color(0xFFFFB547).withOpacity(.16), blurRadius: 7)],
            ),
            child: Text('${index + 1}', style: TextStyle(color: primaryText, fontWeight: FontWeight.w900)),
          ),
          const SizedBox(width: 4),
          Expanded(child: _copyField(_tr('العملة','Paire','Pair'), coin.symbol, color: primaryText, fontSize: 13)),
          const SizedBox(width: 4),
          _copyField(_tr('السعر الحالي','Prix actuel','Current price'), coin.price.toString(), color: primaryText, fontSize: 12),
        ]),
        const SizedBox(height: 0),
        Row(children: [
          Icon(Icons.bar_chart, color: darkMode ? neon : const Color(0xFF23843A), size: 15),
          const SizedBox(width: 2),
          Expanded(child: Text('${_tr('حجم 24 ساعة','Volume 24 h','24h volume')}: ${_compactTradingVolume(coin.volume)}',
            style: TextStyle(color: primaryText, fontWeight: FontWeight.w600, fontSize: 10, height: .95))),
          Text(
            selectedDistance == null
                ? _tr('لا توجد منطقة','Aucune zone','No zone')
                : '${resultFilter == '1d' ? _tr('مسافة 1D','Distance 1D','1D distance') : resultFilter == '4h' ? _tr('مسافة 4H','Distance 4H','4H distance') : resultFilter == 'both' ? _tr('متوسط مسافة الفريمين','Distance moyenne des deux unités','Average distance across timeframes') : _tr('أقرب منطقة','Zone la plus proche','Nearest zone')}: ‎${selectedDistance.toStringAsFixed(2)}%',
            textDirection: TextDirection.rtl,
            style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 10, height: .95),
          ),
        ]),
        if (isValidZone(daily) && isValidZone(four))
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(child: _zoneCard('1D', daily, const Color(0xFFFF3030))),
            const SizedBox(width: 5),
            Expanded(child: _zoneCard('4H', four, const Color(0xFF168BE8))),
          ])
        else ...[
          _zoneCard('1D', daily, const Color(0xFFFF3030)),
          _zoneCard('4H', four, const Color(0xFF168BE8)),
        ],
        _strategySummary(coin),
        if (lastScanAt != null)
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text(
                '${_tr('آخر تحليل لهذه المناطق','Dernière analyse de ces zones','Last analysis of these zones')}: ${_formatScanTime(lastScanAt!)}',
                style: TextStyle(color: secondaryText, fontSize: 9, height: .95),
              ),
            ),
          ),
      ]),
    );
  }
  void _openConditions() {
    const conditionAccent = Color(0xFF249B55);
    final customPriceController = TextEditingController(text: maxPrice?.toString() ?? '');
    final customVolumeController = TextEditingController(text: minVolume?.toStringAsFixed(0) ?? '');
    final symbolController = TextEditingController(text: customSymbol);
    final customDistanceController = TextEditingController(text: proximityPercent?.toString() ?? '');
    final rsiPeriodController = TextEditingController(text: rsiPeriod.toString());
    final volumeMultiplierController = TextEditingController(text: volumeMultiplier.toString());
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: darkMode ? const Color(0xFF001B0B) : const Color(0xFFE6EEE7),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (sheetContext) => StatefulBuilder(builder: (context, setSheet) {
        Widget section(String title, Widget child, IconData icon) => Container(
          margin: const EdgeInsets.symmetric(vertical: 5),
          decoration: BoxDecoration(
            color: darkMode ? const Color(0xFF042A13) : const Color(0xFFDCE9DE),
            border: Border.all(color: darkMode ? conditionAccent.withOpacity(.8) : const Color(0xFF76B783)),
            borderRadius: BorderRadius.circular(16),
          ),
          child: ExpansionTile(
            initiallyExpanded: false,
            iconColor: conditionAccent,
            collapsedIconColor: conditionAccent,
            leading: Icon(icon, color: conditionAccent),
            title: Text(_label(title), style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
            children: [Padding(padding: const EdgeInsets.fromLTRB(10, 0, 10, 12), child: child)],
          ),
        );
        Widget choice<T>(String title, T value, T current, ValueChanged<T> change) => RadioListTile<T>(
          dense: true,
          contentPadding: EdgeInsets.zero,
          activeColor: conditionAccent,
          title: Text(_label(title), style: TextStyle(color: primaryText, fontSize: 13)),
          value: value,
          groupValue: current,
          onChanged: (v) { if (v != null) { change(v); setSheet(() {}); setState(() {}); } },
        );
        return SafeArea(child: SizedBox(
          height: MediaQuery.of(context).size.height * .96,
          child: Column(children: [
            Padding(padding: const EdgeInsets.all(14), child: Row(children: [
              const Icon(Icons.tune, color: conditionAccent),
              const SizedBox(width: 8),
              Expanded(child: Text(_tr('شروط الفحص','Conditions de scan','Scan conditions'), style: TextStyle(color: primaryText, fontSize: 21, fontWeight: FontWeight.bold))),
              IconButton(onPressed: () => Navigator.pop(sheetContext), icon: Icon(Icons.close, color: darkMode ? Colors.white : const Color(0xFF294936))),
            ])),
            Expanded(child: ListView(padding: const EdgeInsets.symmetric(horizontal: 12), children: [
              section('1. أزواج التداول', Column(children: [
                choice('جميع الأزواج', 'all', pairMode, (v) => pairMode=v),
                choice('أزواج USDT فقط', 'usdt', pairMode, (v) => pairMode=v),
                choice('اختيار زوج محدد', 'custom', pairMode, (v) => pairMode=v),
                if (pairMode == 'custom') TextField(controller: symbolController, textCapitalization: TextCapitalization.characters, style: TextStyle(color: primaryText), decoration: InputDecoration(labelText: _tr('مثال: BTCUSDT','Exemple : BTCUSDT','Example: BTCUSDT'), labelStyle: TextStyle(color: secondaryText)), onChanged: (v) { customSymbol=v; }),
              ]), Icons.currency_exchange),
              section('2. سعر العملة (USDT)', Column(children: [
                choice('أقل من أو يساوي 1 USDT', 1.0, maxPrice, (v) => maxPrice=v),
                choice('أقل من أو يساوي 2 USDT', 2.0, maxPrice, (v) => maxPrice=v),
                choice('بدون حد للسعر', null, maxPrice, (v) => maxPrice=v),
                Divider(color: darkMode ? Colors.white24 : const Color(0xFFB5C9B9)),
                TextField(controller: customPriceController, keyboardType: const TextInputType.numberWithOptions(decimal: true), style: TextStyle(color: primaryText), decoration: InputDecoration(labelText: _tr('قيمة مخصصة (USDT)','Valeur personnalisée (USDT)','Custom value (USDT)'), labelStyle: TextStyle(color: secondaryText)), onChanged: (v) { final n=double.tryParse(v); if(n!=null && n>0){maxPrice=n; setSheet((){}); setState((){});} }),
              ]), Icons.attach_money),
              section('3. حجم التداول خلال 24 ساعة', Column(children: [
                choice('≥ 500,000 USDT', 500000.0, minVolume, (v) => minVolume=v),
                choice('≥ 1,000,000 USDT', 1000000.0, minVolume, (v) => minVolume=v),
                choice('≥ 5,000,000 USDT', 5000000.0, minVolume, (v) => minVolume=v),
                choice('≥ 10,000,000 USDT', 10000000.0, minVolume, (v) => minVolume=v),
                choice('بدون حد أدنى', null, minVolume, (v) => minVolume=v),
                TextField(controller: customVolumeController, keyboardType: TextInputType.number, style: TextStyle(color: primaryText), decoration: InputDecoration(labelText: _tr('قيمة مخصصة — حد أدنى USDT','Valeur personnalisée — minimum USDT','Custom value — minimum USDT'), labelStyle: TextStyle(color: secondaryText)), onChanged: (v) { final n=double.tryParse(v); if(n!=null && n>0){minVolume=n; setSheet((){}); setState((){});} }),
              ]), Icons.bar_chart),
              section('4. تحليل مناطق الطلب (Order Block)', Column(children: [
                choice('تحليل الفريمين 1D + 4H', 'both', analysisMode, (v) { analysisMode=v; strategyEnabled['ob1d']=true; strategyEnabled['ob4h']=true; }),
                choice('تحليل يومي فقط (1D)', '1d', analysisMode, (v) { analysisMode=v; strategyEnabled['ob1d']=true; strategyEnabled['ob4h']=false; proximityTarget='1d'; }),
                choice('تحليل أربع ساعات فقط (4H)', '4h', analysisMode, (v) { analysisMode=v; strategyEnabled['ob1d']=false; strategyEnabled['ob4h']=true; proximityTarget='4h'; }),
                Padding(padding: const EdgeInsets.only(top: 6), child: Text(_tr('يعتمد الفحص اليومي على Bullish OB الأحدث وفق خوارزمية ICT الحالية، ويستبعد المناطق المكسورة.','L’analyse journalière utilise le Bullish OB le plus récent selon l’algorithme ICT actuel et exclut les zones invalidées.','Daily analysis uses the latest Bullish OB under the current ICT algorithm and excludes invalidated zones.'), style: TextStyle(color: secondaryText, fontSize: 12))),
              ]), Icons.show_chart),
              section('7. الاستراتيجيات والمؤشرات', Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Text(_tr('إعدادات جاهزة','Profils rapides','Quick presets'), style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
                Wrap(spacing: 6, runSpacing: 5, children: [
                  for (final preset in <(String, String)>[
                    ('ict', 'ICT OB'), ('fvg', 'FVG only'), ('combo', 'ICT + FVG + MSS'), ('all', _tr('الكل','Tout','All')),
                  ])
                    ChoiceChip(
                      label: Text(preset.$2),
                      selected: false,
                      onSelected: (_) {
                        setSheet(() {
                          for (final key in strategyEnabled.keys.toList()) {
                            strategyEnabled[key] = false;
                          }
                          if (preset.$1 == 'ict') {
                            strategyEnabled['ob1d'] = true;
                            strategyEnabled['ob4h'] = true;
                          } else if (preset.$1 == 'fvg') {
                            strategyEnabled['fvg'] = true;
                          } else if (preset.$1 == 'combo') {
                            strategyEnabled['ob1d'] = true;
                            strategyEnabled['ob4h'] = true;
                            strategyEnabled['fvg'] = true;
                            strategyEnabled['mss'] = true;
                          } else {
                            for (final key in strategyEnabled.keys.toList()) {
                              strategyEnabled[key] = true;
                            }
                          }
                        });
                      },
                    ),
                ]),
                const SizedBox(height: 8),
                Wrap(spacing: 8, runSpacing: 6, children: [
                  OutlinedButton.icon(
                    onPressed: () { setSheet(() { for (final key in strategyEnabled.keys.toList()) { strategyEnabled[key] = true; } }); },
                    icon: const Icon(Icons.done_all), label: Text(_tr('تفعيل الكل','Tout activer','Enable all')),
                  ),
                  OutlinedButton.icon(
                    onPressed: () { setSheet(() { for (final key in strategyEnabled.keys.toList()) { strategyEnabled[key] = false; } }); },
                    icon: const Icon(Icons.remove_done), label: Text(_tr('إيقاف الكل','Tout désactiver','Disable all')),
                  ),
                ]),
                SwitchListTile(
                  dense: true, contentPadding: EdgeInsets.zero, activeColor: conditionAccent,
                  title: Text('ICT Bullish OB 1D', style: TextStyle(color: primaryText)),
                  value: strategyEnabled['ob1d'] ?? true,
                  onChanged: (value) { setSheet(() => strategyEnabled['ob1d'] = value); },
                ),
                SwitchListTile(
                  dense: true, contentPadding: EdgeInsets.zero, activeColor: conditionAccent,
                  title: Text('ICT Bullish OB 4H', style: TextStyle(color: primaryText)),
                  value: strategyEnabled['ob4h'] ?? true,
                  onChanged: (value) { setSheet(() => strategyEnabled['ob4h'] = value); },
                ),
                const Divider(),
                for (final item in <(String, String)>[
                  ('fvg', 'Fair Value Gap (FVG)'),
                  ('ema', 'EMA 20 / 50 / 200'),
                  ('rsi', 'RSI 14'),
                  ('volume', _tr('تحليل حجم التداول','Analyse du volume','Volume analysis')),
                  ('liquiditySweep', 'Liquidity Sweep'),
                  ('mss', 'Market Structure Shift (MSS)'),
                ]) ...[
                  SwitchListTile(
                    dense: true, contentPadding: EdgeInsets.zero, activeColor: conditionAccent,
                    title: Text(item.$2, style: TextStyle(color: primaryText)),
                    value: strategyEnabled[item.$1] ?? false,
                    onChanged: (value) { setSheet(() => strategyEnabled[item.$1] = value); },
                  ),
                  if (strategyTimeframes.containsKey(item.$1))
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Wrap(spacing: 6, runSpacing: 4, children: [
                        for (final frame in <String>['15m', '1h', '4h', '1d'])
                          FilterChip(
                            label: Text(frame.toUpperCase()),
                            selected: strategyTimeframes[item.$1]!.contains(frame),
                            onSelected: (selected) {
                              setSheet(() {
                                final frames = strategyTimeframes[item.$1]!;
                                if (selected) { frames.add(frame); } else { frames.remove(frame); }
                                if (frames.isEmpty) frames.add('1h');
                              });
                            },
                          ),
                      ]),
                    ),
                ],
                const Divider(),
                Text(_tr('طريقة تقييم النتائج','Méthode d’évaluation','Result evaluation mode'), style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
                RadioListTile<String>(
                  dense: true, contentPadding: EdgeInsets.zero, activeColor: conditionAccent,
                  title: Text(_tr('نظام النقاط','Système de points','Points system'), style: TextStyle(color: primaryText)),
                  subtitle: Text(_tr('يعرض المرشحين ويرتبهم حسب قوة الإشارات','Affiche et classe selon la force des signaux','Show candidates ranked by signal strength'), style: TextStyle(color: secondaryText, fontSize: 11)),
                  value: 'points', groupValue: strategyMode,
                  onChanged: (value) { if (value != null) setSheet(() => strategyMode = value); },
                ),
                RadioListTile<String>(
                  dense: true, contentPadding: EdgeInsets.zero, activeColor: conditionAccent,
                  title: Text(_tr('الشروط الإلزامية','Conditions obligatoires','Mandatory conditions'), style: TextStyle(color: primaryText)),
                  subtitle: Text(_tr('لا تظهر العملة إلا إذا أكدت كل الاستراتيجيات المفعلة','N’affiche que si toutes les stratégies actives confirment','Show only when every enabled strategy confirms'), style: TextStyle(color: secondaryText, fontSize: 11)),
                  value: 'strict', groupValue: strategyMode,
                  onChanged: (value) { if (value != null) setSheet(() => strategyMode = value); },
                ),
                RadioListTile<String>(
                  dense: true, contentPadding: EdgeInsets.zero, activeColor: conditionAccent,
                  title: Text(_tr('النظام المزدوج','Système double','Hybrid mode'), style: TextStyle(color: primaryText)),
                  subtitle: Text(_tr('يعرض الجميع ويحدد بوضوح العملات المطابقة لكل الشروط','Affiche tout et distingue les confirmations complètes','Show all and mark candidates passing every enabled check'), style: TextStyle(color: secondaryText, fontSize: 11)),
                  value: 'hybrid', groupValue: strategyMode,
                  onChanged: (value) { if (value != null) setSheet(() => strategyMode = value); },
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(_tr('عند إيقاف ICT OB وتشغيل FVG وحده، يبحث الفحص عن فجوات FVG دون اشتراط وجود منطقة OB.','Si ICT OB est désactivé et FVG activé seul, l’analyse recherche les FVG sans exiger une zone OB.','With ICT OB off and FVG on by itself, the scanner searches FVGs without requiring an OB zone.'), style: TextStyle(color: secondaryText, fontSize: 11)),
                ),
                const Divider(),
                Text(_tr('إعدادات المؤشرات','Paramètres des indicateurs','Indicator parameters'), style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
                TextField(
                  controller: rsiPeriodController,
                  keyboardType: TextInputType.number,
                  style: TextStyle(color: primaryText),
                  decoration: InputDecoration(labelText: 'RSI Period (2–50)', labelStyle: TextStyle(color: secondaryText)),
                  onChanged: (value) { final number = int.tryParse(value); if (number != null && number >= 2 && number <= 50) rsiPeriod = number; },
                ),
                TextField(
                  controller: volumeMultiplierController,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  style: TextStyle(color: primaryText),
                  decoration: InputDecoration(labelText: _tr('مضاعف حجم التداول (مثال 1.5)','Multiplicateur de volume (ex. 1,5)','Volume multiplier (e.g. 1.5)'), labelStyle: TextStyle(color: secondaryText)),
                  onChanged: (value) { final number = double.tryParse(value); if (number != null && number >= 1 && number <= 10) volumeMultiplier = number; },
                ),
              ]), Icons.auto_graph),
              section('5. مسافة الاقتراب من المنطقة', Column(children: [
                for (final p in <double?>[1,3,5,10,15,20,null])
                  choice(p == null ? 'بدون شرط اقتراب' : _tr('مسافة ${p.toStringAsFixed(0)}% أو أقل','Distance de ${p.toStringAsFixed(0)}% ou moins','${p.toStringAsFixed(0)}% distance or less'), p, proximityPercent, (v) => proximityPercent=v),
                TextField(controller: customDistanceController, keyboardType: const TextInputType.numberWithOptions(decimal: true), style: TextStyle(color: primaryText), decoration: InputDecoration(labelText: _tr('تحديد مسافة مخصصة (%)','Définir une distance personnalisée (%)','Set custom distance (%)'), labelStyle: TextStyle(color: secondaryText)), onChanged: (v) { final n=double.tryParse(v); if(n!=null && n>0){proximityPercent=n; setSheet((){}); setState((){});} }),
              ]), Icons.radar),
              section('6. منطقة الاقتراب', Column(children: [
                choice('منطقة OB اليومية (1D)', '1d', proximityTarget, (v) => proximityTarget=v),
                choice('منطقة OB أربع ساعات (4H)', '4h', proximityTarget, (v) => proximityTarget=v),
                choice('المنطقتان معاً (1D + 4H)', 'both', proximityTarget, (v) => proximityTarget=v),
              ]), Icons.place),
            ])),
            Padding(padding: const EdgeInsets.all(12), child: Row(children: [
              Expanded(child: OutlinedButton.icon(
                onPressed: () { setSheet(() { pairMode='usdt'; customSymbol=''; maxPrice=2; minVolume=500000; analysisMode='both'; proximityPercent=5; proximityTarget='1d'; for (final key in strategyEnabled.keys.toList()) { strategyEnabled[key] = key == 'ob1d' || key == 'ob4h'; } strategyMode='points'; rsiPeriod=14; volumeMultiplier=1.5; rsiPeriodController.text='14'; volumeMultiplierController.text='1.5'; strategyTimeframes['fvg'] = <String>{'1h'}; strategyTimeframes['ema'] = <String>{'4h'}; strategyTimeframes['rsi'] = <String>{'1h'}; strategyTimeframes['volume'] = <String>{'1h'}; strategyTimeframes['liquiditySweep'] = <String>{'1h'}; strategyTimeframes['mss'] = <String>{'1h'}; customPriceController.text=''; customVolumeController.text=''; symbolController.text=''; customDistanceController.text=''; }); setState((){}); },
                icon: const Icon(Icons.refresh), label: Text(_tr('إعادة تعيين','Réinitialiser','Reset')),
                style: OutlinedButton.styleFrom(foregroundColor: conditionAccent, side: const BorderSide(color: conditionAccent)),
              )),
              const SizedBox(width: 8),
              Expanded(child: ElevatedButton.icon(
                onPressed: () async { setState(() {}); await _saveStrategyPreferences(); if (sheetContext.mounted) Navigator.pop(sheetContext); },
                icon: const Icon(Icons.check), label: Text(_tr('اعتماد الشروط','Appliquer les conditions','Apply conditions')),
                style: ElevatedButton.styleFrom(backgroundColor: conditionAccent, foregroundColor: Colors.black),
              )),
            ])),
          ]),
        ));
      }),
    ).whenComplete(() { customPriceController.dispose(); customVolumeController.dispose(); symbolController.dispose(); customDistanceController.dispose(); rsiPeriodController.dispose(); volumeMultiplierController.dispose(); });
  }


  String _pageTitle() {
    switch (selectedTab) {
      case 1: return _tr('معايير الصيد', 'Critères de détection', 'Hunt Criteria');
      case 3: return _tr('مركز التنبيهات', 'Centre des alertes', 'Alert Center');
      case 4: return _tr('سجل التحليل', 'Historique d’analyse', 'Analysis History');
      case 5: return _tr('التخصيص والإعدادات', 'Personnalisation', 'Preferences');
      case 6: return _tr('سجل الإشعارات', 'Historique des notifications', 'Notification history');
      default: return _tr('مركز صيد الفرص', 'Centre de détection', 'Opportunity Center');
    }
  }

  Widget _pageHeader(IconData icon, String title, String subtitle, {Color accent = conditionAccent}) => const SizedBox(height: 124);

  Widget _fixedTopBanner() {
    if (selectedTab == 0) {
      return Container(
        margin: const EdgeInsets.only(top: 6),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(28),
          border: Border.all(color: darkMode ? const Color(0xFF32C96A) : const Color(0xFF78A989), width: 1.2),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: darkMode
                ? const [Color(0xFF062A18), Color(0xFF00150B), Color(0xFF0A321D)]
                : const [Color(0xFFE5F5E9), Color(0xFFF8FCF8), Color(0xFFDCEDE0)],
          ),
        ),
        child: AspectRatio(
          aspectRatio: 3,
          child: Image.asset(
            darkMode ? 'assets/images/header_dark.png' : 'assets/images/header_light.png',
            fit: BoxFit.contain,
            alignment: Alignment.center,
            errorBuilder: (context, error, stackTrace) => Center(
              child: Text('SMART ALERT HUNTER', style: TextStyle(color: primaryText, fontWeight: FontWeight.w900)),
            ),
          ),
        ),
      );
    }
    final accent = _pageAccentForTab();
    final title = selectedTab == 2
        ? _tr('آخر نتائج الفحص', 'Derniers résultats d’analyse', 'Latest scan results')
        : _pageTitle();
    final subtitle = selectedTab == 2
        ? _tr('العملات ذات مناطق الطلب الصالحة مرتبة حسب الأقرب','Paires avec zones de demande valides, classées par proximité','Valid demand zones ranked by nearest distance')
        : selectedTab == 1
            ? _tr('تحكم في أزواج التداول والسعر والسيولة والفريمات','Réglez les paires, le prix, la liquidité et les unités','Control pairs, price, liquidity and timeframes')
            : selectedTab == 3
                ? _tr('إدارة التنبيهات ومراقبة اقتراب العملات من مناطق OB','Gérez les alertes et surveillez les zones OB','Manage alerts and monitor coins approaching OB zones')
                : selectedTab == 4
                    ? _tr('تقارير الفحص وسجل النتائج السابقة','Rapports d’analyse et historique des résultats','Scan reports and previous results')
                    : selectedTab == 5
                        ? _tr('خصص اللغة والمظهر وتجربة استخدام التطبيق','Personnalisez la langue et l’apparence','Personalize language and appearance')
                        : _tr('جميع الإشعارات مرتبة من الأحدث إلى الأقدم','Toutes les notifications, de la plus récente à la plus ancienne','All notifications, newest first');
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(28),
        gradient: LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: selectedTab == 3
              ? (darkMode
                  ? [const Color(0xFF3A1720), const Color(0xFF281018), const Color(0xFF170B10)]
                  : [const Color(0xFFFFE7EA), const Color(0xFFFFF7F8), const Color(0xFFF7DDE2)])
              : darkMode
                  ? [Color.lerp(const Color(0xFF00170C), accent, .32)!, Color.lerp(const Color(0xFF062718), accent, .18)!, const Color(0xFF00170C)]
                  : [Color.lerp(const Color(0xFFF0F8F1), accent, .18)!, const Color(0xFFFAFDFA), Color.lerp(const Color(0xFFE0EFE3), accent, .12)!],
        ),
        border: Border.all(color: accent.withOpacity(darkMode ? .72 : .58), width: 1.15),
        boxShadow: [BoxShadow(color: accent.withOpacity(darkMode ? .10 : .06), blurRadius: 12, offset: const Offset(0, 3))],
      ),
      child: Row(children: [
        Container(width: 46, height: 46, decoration: BoxDecoration(color: accent.withOpacity(darkMode ? .16 : .12), borderRadius: BorderRadius.circular(17)), child: Icon(selectedTab == 2 ? Icons.candlestick_chart : selectedTab == 3 ? Icons.notifications_active : selectedTab == 4 ? Icons.assessment : selectedTab == 5 ? Icons.tune : selectedTab == 6 ? Icons.history : Icons.analytics, color: accent, size: 25)),
        const SizedBox(width: 12),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: primaryText, fontSize: 18, fontWeight: FontWeight.w900)),
          const SizedBox(height: 3),
          Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(color: secondaryText, fontSize: 11.5, height: 1.25)),
        ])),
        const SizedBox(width: 8),
        SizedBox(width: 42, height: 42, child: CustomPaint(painter: _MiniMarketArtwork(accent: accent))),
      ]),
    );
  }



  Widget homeView() => ListView(padding: const EdgeInsets.fromLTRB(12, 12, 12, 124), children: [
    const SizedBox(height: 160),
    panel(Column(children: [
      Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        const Icon(Icons.verified, color: conditionAccent),
        const SizedBox(width: 6),
        Text(_tr('ملخص شروط الفحص','Résumé des conditions','Scan conditions summary'), style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 18)),
        const Spacer(),
        IconButton(onPressed: _openConditions, icon: const Icon(Icons.edit, color: conditionAccent)),
      ]),
      Text(_conditionsSummary(), textAlign: TextAlign.center, style: TextStyle(color: primaryText, height: 1.5)),
    ])),
    Row(children: [
      Expanded(child: ElevatedButton.icon(
        onPressed: _openConditions,
        icon: const Icon(Icons.settings),
        label: FittedBox(fit: BoxFit.scaleDown, child: Text(_tr('شروط الفحص','Conditions','Conditions'), maxLines: 1)),
        style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF0754C8), foregroundColor: Colors.white, minimumSize: const Size.fromHeight(56), padding: const EdgeInsets.symmetric(horizontal: 8)),
      )),
      const SizedBox(width: 8),
      Expanded(child: ElevatedButton.icon(
        onPressed: loading || analyzing ? _requestStopScan : runFullScan,
        icon: Icon(loading || analyzing ? Icons.stop_circle : Icons.search),
        label: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            loading || analyzing
                ? _tr('إيقاف الفحص','Arrêter l’analyse','Stop scan')
                : _tr('بدء فحص السوق','Lancer l’analyse du marché','Start market scan'),
            maxLines: 1,
          ),
        ),
        style: ElevatedButton.styleFrom(
          backgroundColor: loading || analyzing ? Colors.red.shade700 : const Color(0xFF249B55),
          foregroundColor: Colors.white,
          minimumSize: const Size.fromHeight(56),
          padding: const EdgeInsets.symmetric(horizontal: 8)),
      )),
    ]),
    const SizedBox(height: 18),
    Row(children: [
      _metric(coins.length.toString(), _tr('زوج مفحوص','Paires filtrées','Pairs filtered'), Icons.bar_chart),
      _metric(obZones1D.values.where(isValidZone).length.toString(), 'OB 1D', Icons.calendar_month),
      _metric(obZones4H.values.where(isValidZone).length.toString(), 'OB 4H', Icons.analytics),
      _metric((obZones1D.values.where(isValidZone).length + obZones4H.values.where(isValidZone).length).toString(), _tr('إجمالي مناطق OB','Total des zones OB','Total OB zones'), Icons.check_circle),
    ]),
    Container(
      margin: const EdgeInsets.symmetric(vertical: 5),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: darkMode ? const Color(0xFF092416) : const Color(0xFFF0F7F1),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: conditionAccent.withOpacity(darkMode ? .55 : .42)),
      ),
      child: SwitchListTile(
        dense: true,
        visualDensity: const VisualDensity(horizontal: -2, vertical: -2),
        contentPadding: const EdgeInsets.symmetric(horizontal: 4),
        value: continuousObMonitoringEnabled,
        onChanged: _setContinuousObMonitoring,
        activeColor: conditionAccent,
        secondary: Icon(Icons.radar, color: continuousObMonitoringEnabled ? conditionAccent : secondaryText, size: 23),
        title: Text(
          _tr('مراقبة مناطق OB وإرسال إشعارات عند الاقتراب','Surveiller les zones OB et envoyer des notifications à proximité','Monitor OB zones and send proximity notifications'),
          style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 13),
          maxLines: 2,
        ),
        subtitle: Text(
          continuousObMonitoringEnabled
              ? _tr('المراقبة السحابية مفعّلة','Surveillance cloud activée','Cloud monitoring is enabled')
              : _tr('المراقبة متوقفة — فعّلها لاستقبال الإشعارات','Surveillance désactivée — activez-la pour recevoir des notifications','Monitoring is off — enable it to receive notifications'),
          style: TextStyle(color: secondaryText, fontSize: 10.5),
          maxLines: 2,
        ),
      ),
    ),
    panel(Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(children: [
          Expanded(
            child: Text(
              _tr('تقدم تحليل الأزواج', 'Progression de l’analyse des paires', 'Pair analysis progress'),
              style: TextStyle(color: primaryText, fontWeight: FontWeight.bold),
            ),
          ),
          Text(
            loading
                ? _tr('جاري جلب بيانات السوق...','Chargement des données du marché...','Loading market data...')
                : '${(analysisProgress * 100).round()}%',
            style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: loading ? 11 : 17),
          ),
        ]),
        const SizedBox(height: 9),
        ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: TweenAnimationBuilder<double>(
            tween: Tween<double>(begin: 0.0, end: analysisProgress),
            duration: const Duration(milliseconds: 450),
            curve: Curves.easeInOut,
            builder: (context, animatedProgress, child) =>
                LinearProgressIndicator(
              value: loading ? null : animatedProgress,
              minHeight: 10,
              color: conditionAccent,
              backgroundColor: darkMode ? Colors.white12 : const Color(0xFFC8D8CB),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: Text(
            '${analyzedSymbols.length} / ${coins.length} ${_tr('زوج تم تحليله', 'paires analysées', 'pairs analyzed')}',
            style: TextStyle(color: secondaryText, fontSize: 11),
          ),
        ),
        const Divider(height: 20),
        Row(children: [
          const Icon(Icons.access_time, color: conditionAccent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '${_tr('آخر فحص', 'Dernière analyse', 'Last scan')}: ${lastScanAt == null ? _tr('لم يتم الفحص بعد', 'Aucune analyse pour le moment', 'Not scanned yet') : _formatScanTime(lastScanAt!)}',
              style: TextStyle(color: primaryText),
            ),
          ),
          if (loading || analyzing)
            const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: conditionAccent)),
        ]),
      ],
    )),
    ElevatedButton.icon(
      onPressed: hasAnalysisRun ? () => _navigateToTab(2) : null,
      icon: const Icon(Icons.history),
      label: Text(_tr('عرض آخر نتائج الفحص', 'Voir les derniers résultats', 'View latest scan results')),
      style: ElevatedButton.styleFrom(
        backgroundColor: darkMode ? const Color(0xFF063E1D) : const Color(0xFFDCEFE1),
        foregroundColor: darkMode ? Colors.white : const Color(0xFF176B3A),
        side: BorderSide(color: darkMode ? conditionAccent : const Color(0xFF9BCBA5)),
        padding: const EdgeInsets.symmetric(vertical: 14),
      ),
    ),
    panel(Column(children: [
      Text(_tr('أحدث النتائج','Derniers résultats','Latest results'), style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 18)),
      if (displayedCoins.isEmpty) Padding(padding: const EdgeInsets.all(8), child: Text(_tr('لا توجد نتائج محفوظة بعد','Aucun résultat enregistré pour le moment','No saved results yet'), style: TextStyle(color: secondaryText)))
      else ...displayedCoins.take(3).map((c) => Row(children: [
        Expanded(child: Text(c.symbol, textDirection: TextDirection.ltr, style: TextStyle(color: primaryText, fontWeight: FontWeight.bold))),
        Text(c.price.toString(), style: TextStyle(color: primaryText)),
        const SizedBox(width: 8),
        Text('${nearestValidDistance(c.symbol)?.toStringAsFixed(2) ?? '--'}%', style: TextStyle(color: primaryText)),
      ])),
    ])),
    panel(Text(status, style: TextStyle(color: secondaryText))),
  ]);

  Widget conditionsView() => ListView(padding: const EdgeInsets.fromLTRB(12, 10, 12, 120), children: [
    _pageHeader(Icons.tune, _tr('معايير الصيد','Critères de détection','Hunt Criteria'), _tr('تحكم في أزواج التداول والسعر والسيولة والفريمات','Réglez les paires, le prix, la liquidité et les unités','Control pairs, price, liquidity and timeframes'), accent: const Color(0xFFB58CFF)),
    panel(Text(_tr('ملخص معايير الفحص','Résumé des critères','Scan criteria summary'), style: TextStyle(color: primaryText, fontSize: 17, fontWeight: FontWeight.bold))),
    panel(Text(_conditionsSummary(), style: TextStyle(color: primaryText))),
    ElevatedButton.icon(onPressed: _openConditions, icon: const Icon(Icons.tune), label: Text(_tr('تعديل شروط الفحص','Modifier les conditions','Edit scan conditions'))),
    ElevatedButton(onPressed: () => _navigateToTab(0), child: Text(_tr('العودة إلى الرئيسية','Retour à l’accueil','Back to home'))),
  ]);

  Widget resultsView() => Stack(children: [
    Positioned.fill(
      child: filteredCoins.isEmpty
          ? Padding(
              padding: const EdgeInsets.fromLTRB(12, 142, 12, 112),
              child: Center(child: Text(hasAnalysisRun ? _tr('لا توجد نتائج ضمن هذا الاختيار','Aucun résultat pour cette sélection','No results for this selection') : _tr('لا توجد نتائج بعد','Aucun résultat pour le moment','No results yet'), style: TextStyle(color: secondaryText))),
            )
          : ScrollbarTheme(
              data: ScrollbarThemeData(
                thumbColor: WidgetStatePropertyAll(const Color(0xFFFFB547)),
                trackVisibility: const WidgetStatePropertyAll(true),
                trackColor: WidgetStatePropertyAll(const Color(0xFFFFB547).withOpacity(.22)),
              ),
              child: Scrollbar(
                controller: _resultsScrollController,
                thumbVisibility: true,
                trackVisibility: true,
                interactive: true,
                scrollbarOrientation: ScrollbarOrientation.right,
                mainAxisMargin: 76,
                crossAxisMargin: 2,
                minThumbLength: 60,
                thickness: 7,
                radius: const Radius.circular(10),
                child: ListView.builder(
                  controller: _resultsScrollController,
                  padding: const EdgeInsets.fromLTRB(8, 142, 8, 112),
                  itemCount: filteredCoins.length,
                  itemBuilder: (context, index) => _coinCard(filteredCoins[index], index),
                ),
              ),
            ),
    ),
    Positioned(
      left: 12,
      right: 12,
      bottom: 8,
      child: SafeArea(
        top: false,
        child: Container(
          margin: const EdgeInsets.only(top: 4),
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
          decoration: BoxDecoration(
            color: darkMode ? const Color(0xFF171307) : const Color(0xFFFFF9E9),
            borderRadius: BorderRadius.circular(34),
            border: Border.all(color: const Color(0xFFFFB547).withOpacity(darkMode ? .82 : .78), width: 1.15),
            boxShadow: [BoxShadow(color: const Color(0xFFFFB547).withOpacity(darkMode ? .14 : .12), blurRadius: 14, offset: const Offset(0, 4))],
          ),
          child: Row(children: [
            IconButton(
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 36, minHeight: 38),
              onPressed: _goBackToPreviousTab,
              icon: Icon(Icons.arrow_forward, color: const Color(0xFFFFB547), size: 23),
              tooltip: _tr('العودة إلى الرئيسية','Retour à l’accueil','Back to home'),
            ),
            const SizedBox(width: 2),
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(children: [
                  for (final f in [('1d','1D'),('4h','4H'),('both',_tr('كلا الفريمين','Les deux unités','Both timeframes')),('all',_tr('جميعهم','Tous','All'))])
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 5),
                      child: ChoiceChip(
                        label: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                          child: Text(f.$2),
                        ),
                        selected: resultFilter == f.$1,
                        selectedColor: const Color(0xFFFFB547),
                        backgroundColor: darkMode ? const Color(0xFF29200D) : const Color(0xFFFFF0C9),
                        side: BorderSide(color: resultFilter == f.$1 ? const Color(0xFFFFB547) : const Color(0xFF9D7A36).withOpacity(.65)),
                        labelStyle: TextStyle(
                          color: resultFilter == f.$1 ? const Color(0xFF211805) : (darkMode ? Colors.white : const Color(0xFF59451D)),
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                        onSelected: (_) => setState(() => resultFilter = f.$1),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                ]),
              ),
            ),
          ]),
        ),
      ),
    ),
    if (loading || analyzing)
      const Positioned(
        top: 124,
        left: 12,
        right: 12,
        child: LinearProgressIndicator(minHeight: 2, color: Color(0xFFFFB547), backgroundColor: Colors.white12),
      ),
  ]);

  Widget infoView(String title, IconData icon, String message) => ListView(children: [
    panel(Row(children: [Icon(icon, color: neon), const SizedBox(width: 8), Text(title, style: TextStyle(color: primaryText, fontSize: 20, fontWeight: FontWeight.bold))])),
    panel(Text(message, style: TextStyle(color: secondaryText))),
  ]);

  List<Map<String, dynamic>> notificationHistory = <Map<String, dynamic>>[];

  Future<void> _restoreNotificationHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('smart_alert_notification_history');
    if (raw == null || !mounted) return;
    try {
      final decoded = jsonDecode(raw) as List;
      final items = decoded.whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item)).toList();
      items.sort((a, b) => (b['receivedAt'] ?? '').toString()
          .compareTo((a['receivedAt'] ?? '').toString()));
      if (mounted) setState(() => notificationHistory = items);
    } catch (_) {}
  }

  Future<void> _copyNotificationSymbol(String symbol) async {
    final value = symbol.trim().toUpperCase();
    if (value.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(_tr('تم نسخ رمز العملة: $value',
          'Symbole copié : $value', 'Coin symbol copied: $value'))),
    );
  }

  String _notificationDateLabel(Object? raw) {
    final date = raw is String ? DateTime.tryParse(raw)?.toLocal() : null;
    if (date == null) return _tr('وقت غير معروف', 'Heure inconnue', 'Unknown time');
    return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}  ${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
  }

  Widget notificationHistoryView() => ListView(
    padding: const EdgeInsets.fromLTRB(12, 10, 12, 120),
    children: [
      _pageHeader(Icons.history, _tr('سجل الإشعارات', 'Historique des notifications', 'Notification history'),
        _tr('جميع الإشعارات مرتبة من الأحدث إلى الأقدم', 'Toutes les notifications, de la plus récente à la plus ancienne', 'All notifications, newest first'),
        accent: const Color(0xFF42C7D8)),
      TextField(
        style: TextStyle(color: primaryText),
        decoration: InputDecoration(
          hintText: _tr('ابحث في الإشعارات أو برمز العملة','Rechercher une notification ou une paire','Search notifications or a coin symbol'),
          hintStyle: TextStyle(color: secondaryText, fontSize: 12),
          prefixIcon: Icon(Icons.search, color: conditionAccent),
          filled: true,
          fillColor: darkMode ? const Color(0xFF0A263A) : const Color(0xFFEAF5FF),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
        ),
        onChanged: (value) => setState(() => notificationSearch = value),
      ),
      if (notificationHistory.isEmpty)
        panel(Text(_tr('لا توجد إشعارات محفوظة بعد', 'Aucune notification enregistrée', 'No saved notifications yet'),
          style: TextStyle(color: secondaryText)))
      else
        ...filteredNotificationHistory.map((item) {
          final symbol = (item['symbol'] ?? '').toString();
          return panel(ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const CircleAvatar(child: Icon(Icons.notifications_active)),
            title: Text(symbol.isEmpty ? (item['title'] ?? 'Smart Alert Hunter').toString() : symbol,
              style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
            subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if ((item['body'] ?? '').toString().isNotEmpty)
                Text(item['body'].toString(), style: TextStyle(color: secondaryText)),
              const SizedBox(height: 4),
              Text(_notificationDateLabel(item['receivedAt']),
                style: TextStyle(color: secondaryText, fontSize: 11)),
            ]),
            trailing: symbol.isEmpty ? null : IconButton(
              tooltip: _tr('نسخ الرمز', 'Copier le symbole', 'Copy symbol'),
              icon: const Icon(Icons.copy, color: neon),
              onPressed: () => _copyNotificationSymbol(symbol),
            ),
            onTap: symbol.isEmpty ? null : () => _copyNotificationSymbol(symbol),
          ));
        }),
    ],
  );

  Widget alertsView() => ListView(padding: const EdgeInsets.fromLTRB(12, 10, 12, 120), children: [
    _pageHeader(Icons.notifications_active, _tr('مركز التنبيهات','Centre des alertes','Alert Center'), _tr('إدارة التنبيهات ومراقبة اقتراب العملات من مناطق OB','Gérez les alertes et surveillez les zones OB','Manage alerts and monitor coins approaching OB zones'), accent: const Color(0xFFC94F62)),
    _alertsPanel(ListTile(
      leading: Container(
        width: 40, height: 40,
        decoration: BoxDecoration(
          color: const Color(0xFFC94F62).withOpacity(darkMode ? .18 : .12),
          borderRadius: BorderRadius.circular(14),
        ),
        child: const Icon(Icons.history, color: Color(0xFFC94F62)),
      ),
      title: Text(_tr('سجل الإشعارات', 'Historique des notifications', 'Notification history'),
        style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
      subtitle: Text(_tr('عرض الإشعارات مع تاريخ ووقت وصولها', 'Voir les notifications et leur date de réception', 'View notifications with their received date and time'),
        style: TextStyle(color: secondaryText)),
      trailing: Icon(Icons.chevron_right, color: secondaryText),
      onTap: () {
        _restoreNotificationHistory();
        _navigateToTab(6);
      },
    )),
    TextField(
      style: TextStyle(color: primaryText),
      decoration: InputDecoration(
        hintText: _tr('ابحث عن عملة في التنبيهات','Rechercher une paire dans les alertes','Search alerts by coin'),
        hintStyle: TextStyle(color: secondaryText, fontSize: 12),
        prefixIcon: Icon(Icons.search, color: const Color(0xFFC94F62)),
        filled: true,
        fillColor: darkMode ? const Color(0xFF2B1720) : const Color(0xFFFFF0F1),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(color: const Color(0xFFC94F62).withOpacity(darkMode ? .65 : .75)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: const BorderSide(color: Color(0xFFC94F62), width: 1.5),
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: const BorderSide(color: Color(0xFFC94F62)),
        ),
      ),
      onChanged: (value) => setState(() => alertSearch = value),
    ),
    if (!hasAnalysisRun || displayedCoins.isEmpty)
      _alertsPanel(Text(_tr('لا توجد تنبيهات حالياً. نفّذ فحصاً جديداً أولاً.','Aucune alerte pour le moment. Lancez d’abord une nouvelle analyse.','No alerts yet. Run a new scan first.'), style: TextStyle(color: secondaryText)))
    else if (alertCoins.isEmpty)
      _alertsPanel(Text(_tr('لا توجد عملات تطابق البحث ضمن نطاق التنبيه الحالي.','Aucune paire ne correspond à la recherche dans la plage d’alerte actuelle.','No coins match this search within the current alert range.'), style: TextStyle(color: secondaryText)))
    else ...alertCoins.map((c) => _alertsPanel(Row(children: [
      Container(
        decoration: BoxDecoration(
          color: enabledAlertSymbols.contains(c.symbol)
              ? const Color(0xFFC94F62).withOpacity(darkMode ? .20 : .12)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
        ),
        child: IconButton(
          tooltip: enabledAlertSymbols.contains(c.symbol) ? _tr('إيقاف تنبيه هذه العملة','Désactiver l’alerte','Disable this coin alert') : _tr('تفعيل تنبيه هذه العملة','Activer l’alerte','Enable this coin alert'),
          onPressed: () => _toggleCoinAlert(c.symbol),
          icon: Icon(enabledAlertSymbols.contains(c.symbol) ? Icons.notifications_active : Icons.notifications_none, color: enabledAlertSymbols.contains(c.symbol) ? const Color(0xFFC94F62) : secondaryText),
        ),
      ),
      const SizedBox(width: 8),
      Expanded(child: Text(_tr('${c.symbol} قريب من منطقة OB بنسبة ${ (nearestValidDistance(c.symbol) ?? 0).toStringAsFixed(2)}%','${c.symbol} est proche d’une zone OB de ${(nearestValidDistance(c.symbol) ?? 0).toStringAsFixed(2)}%','${c.symbol} is near an OB zone by ${(nearestValidDistance(c.symbol) ?? 0).toStringAsFixed(2)}%'), style: TextStyle(color: primaryText))),
      Text('${(nearestValidDistance(c.symbol) ?? 0).toStringAsFixed(2)}%',
          style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 11)),
    ]))),
    _alertsPanel(Text(_tr('تعمل المراقبة السحابية عند تفعيلها وإعداد Firebase وGitHub Actions.','La surveillance cloud fonctionne après activation et configuration de Firebase et GitHub Actions.','Cloud monitoring works when enabled and Firebase and GitHub Actions are configured.'), style: TextStyle(color: primaryText))),
  ]);

  List<Coin> get filteredReportCoins {
    final query = reportSearch.trim().toUpperCase();
    return displayedCoins.where((coin) {
      if (query.isNotEmpty && !coin.symbol.toUpperCase().contains(query)) return false;
      final daily = isValidZone(obZones1D[coin.symbol]);
      final four = isValidZone(obZones4H[coin.symbol]);
      if (reportFrameFilter == '1d' && !daily) return false;
      if (reportFrameFilter == '4h' && !four) return false;
      if (reportFrameFilter == 'both' && !(daily && four)) return false;
      return true;
    }).toList();
  }

  List<Map<String, dynamic>> get filteredReportHistory {
    final now = DateTime.now();
    final query = reportSearch.trim().toUpperCase();
    return scanHistory.where((record) {
      final rawDate = record['scannedAt'] as String?;
      final date = rawDate == null ? null : DateTime.tryParse(rawDate);
      if (reportPeriodFilter != 'all' && date != null) {
        final days = reportPeriodFilter == '7d' ? 7 : 30;
        if (now.difference(date).inDays > days) return false;
      }
      final savedCoins = (record['coins'] as List<dynamic>? ?? <dynamic>[])
          .whereType<Map>()
          .where((coin) => !isStablecoinSymbol((coin['symbol'] ?? '').toString()))
          .toList();
      if (query.isNotEmpty && !savedCoins.any((coin) =>
          (coin['symbol']?.toString() ?? '').toUpperCase().contains(query))) {
        return false;
      }
      if (reportFrameFilter != 'all') {
        final matchesFrame = savedCoins.any((coin) {
          final daily = coin['ob1d'] != null;
          final four = coin['ob4h'] != null;
          if (reportFrameFilter == '1d') return daily;
          if (reportFrameFilter == '4h') return four;
          return daily && four;
        });
        if (!matchesFrame) return false;
      }
      return true;
    }).toList();
  }

  String _csvCell(Object? value) {
    final text = value?.toString() ?? '';
    return '"${text.replaceAll('"', '""')}"';
  }

  Future<void> _copyReportCsv() async {
    final rows = <List<Object?>>[
      ['Symbol', 'Price', 'Volume24hUSDT', 'OB1D_Low', 'OB1D_High', 'OB1D_DistancePercent', 'OB4H_Low', 'OB4H_High', 'OB4H_DistancePercent'],
    ];
    for (final coin in filteredReportCoins) {
      final daily = obZones1D[coin.symbol];
      final four = obZones4H[coin.symbol];
      rows.add([
        coin.symbol, coin.price, coin.volume,
        daily?.low, daily?.high, daily?.distance,
        four?.low, four?.high, four?.distance,
      ]);
    }
    final csv = rows.map((row) => row.map(_csvCell).join(',')).join('\r\n');
    await Clipboard.setData(ClipboardData(text: csv));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(_tr('تم نسخ التقرير بصيغة CSV','Rapport CSV copié','CSV report copied'))),
    );
  }

  String _reportDateLabel(Object? value) {
    final date = value is String ? DateTime.tryParse(value)?.toLocal() : null;
    if (date == null) return _tr('وقت غير معروف','Heure inconnue','Unknown time');
    return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}  ${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
  }


  List<Coin> get reportNearestCoins {
    final result = List<Coin>.from(filteredReportCoins);
    result.sort((a, b) =>
        (nearestValidDistance(a.symbol) ?? double.infinity)
            .compareTo(nearestValidDistance(b.symbol) ?? double.infinity));
    return result.take(5).toList();
  }

  int get reportDailyOnlyCount => displayedCoins.where((coin) =>
      isValidZone(obZones1D[coin.symbol]) &&
      !isValidZone(obZones4H[coin.symbol])).length;

  int get reportFourHourOnlyCount => displayedCoins.where((coin) =>
      !isValidZone(obZones1D[coin.symbol]) &&
      isValidZone(obZones4H[coin.symbol])).length;

  int get reportBothFramesCount => displayedCoins.where((coin) =>
      isValidZone(obZones1D[coin.symbol]) &&
      isValidZone(obZones4H[coin.symbol])).length;

  int get reportBroken1DCount =>
      obZones1D.values.where((zone) => zone?.breaker == true).length;

  int get reportBroken4HCount =>
      obZones4H.values.where((zone) => zone?.breaker == true).length;

  Widget _reportCoverageRow(String label, int count, int total, Color color) {
    final ratio = total <= 0 ? 0.0 : (count / total).clamp(0.0, 1.0).toDouble();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(label, style: TextStyle(color: primaryText, fontSize: 12, fontWeight: FontWeight.w600))),
          Text('${count} / ${total}  (${(ratio * 100).toStringAsFixed(1)}%)',
              style: TextStyle(color: primaryText, fontSize: 11, fontWeight: FontWeight.bold)),
        ]),
        const SizedBox(height: 5),
        ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: LinearProgressIndicator(
            value: ratio,
            minHeight: 7,
            color: color,
            backgroundColor: color.withOpacity(.13),
          ),
        ),
      ]),
    );
  }

  Widget _reportNearestCoinTile(Coin coin) {
    final daily = obZones1D[coin.symbol];
    final four = obZones4H[coin.symbol];
    final useDaily = isValidZone(daily) &&
        (!isValidZone(four) || daily!.distance <= four!.distance);
    final zone = useDaily ? daily : four;
    final frame = useDaily ? '1D' : '4H';
    final distance = zone?.distance ?? 0;
    final color = useDaily ? const Color(0xFFFF6464) : const Color(0xFF55B6FF);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(children: [
        Container(
          width: 38,
          height: 34,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: color.withOpacity(.13),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: color.withOpacity(.4)),
          ),
          child: Text(frame, style: TextStyle(color: primaryText, fontSize: 11, fontWeight: FontWeight.w900)),
        ),
        const SizedBox(width: 9),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(coin.symbol, style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
          Text('${_tr('منطقة OB','Zone OB','OB zone')}: ${zone?.low.toStringAsPrecision(7) ?? '--'} – ${zone?.high.toStringAsPrecision(7) ?? '--'}',
              style: TextStyle(color: secondaryText, fontSize: 10)),
        ])),
        Text('${distance.toStringAsFixed(2)}%',
            style: TextStyle(color: primaryText, fontWeight: FontWeight.w900, fontSize: 13)),
      ]),
    );
  }


  Widget _scanComparisonPanel() {
    if (scanHistory.length < 2) {
      return _reportPanel(Text(
        _tr('ستظهر المقارنة بعد إتمام فحصين على الأقل.',
            'La comparaison sera disponible après au moins deux analyses.',
            'Comparison will be available after at least two completed scans.'),
        style: TextStyle(color: secondaryText),
      ));
    }
    final previous = scanHistory[1];
    final previousCoins = (previous['coins'] as List<dynamic>? ?? <dynamic>[])
        .whereType<Map>()
        .where((coin) => !isStablecoinSymbol((coin['symbol'] ?? '').toString()))
        .toList();
    final previousSymbols = previousCoins
        .map((coin) => (coin['symbol'] ?? '').toString())
        .where((symbol) => symbol.isNotEmpty)
        .toSet();
    final currentSymbols = displayedCoins.map((coin) => coin.symbol).toSet();
    final added = currentSymbols.difference(previousSymbols).toList()..sort();
    final removed = previousSymbols.difference(currentSymbols).toList()..sort();
    final previous1D = (previous['valid1D'] as num?)?.toInt() ?? 0;
    final previous4H = (previous['valid4H'] as num?)?.toInt() ?? 0;
    final current1D = obZones1D.values.where(isValidZone).length;
    final current4H = obZones4H.values.where(isValidZone).length;
    Widget count(String label, int value, Color color) => Expanded(
      child: Column(children: [
        Text(value > 0 ? '+$value' : value.toString(),
            style: TextStyle(color: primaryText, fontSize: 19, fontWeight: FontWeight.w900)),
        Text(label, textAlign: TextAlign.center,
            style: TextStyle(color: secondaryText, fontSize: 10)),
      ]),
    );
    return _reportPanel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(_tr('مقارنة آخر فحص بالفحص السابق','Comparaison avec l’analyse précédente','Latest scan vs previous scan'),
          style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
      const SizedBox(height: 5),
      Text(_tr('الفحص السابق','Analyse précédente','Previous scan') + ': ${_reportDateLabel(previous['scannedAt'])}',
          style: TextStyle(color: secondaryText, fontSize: 10)),
      const SizedBox(height: 10),
      Row(children: [
        count(_tr('عملات جديدة','Nouvelles paires','New coins'), added.length, conditionAccent),
        count(_tr('عملات اختفت','Paires absentes','No longer found'), removed.length, Colors.orange),
        count('OB 1D', current1D - previous1D, const Color(0xFFFF6464)),
        count('OB 4H', current4H - previous4H, const Color(0xFF168BE8)),
      ]),
      if (added.isNotEmpty) ...[
        const SizedBox(height: 8),
        Text(_tr('ظهرت الآن','Nouvelles','New') + ': ${added.take(8).join(', ')}',
            style: TextStyle(color: primaryText, fontSize: 11)),
      ],
      if (removed.isNotEmpty) ...[
        const SizedBox(height: 4),
        Text(_tr('لم تعد موجودة','Disparues','No longer present') + ': ${removed.take(8).join(', ')}',
            style: TextStyle(color: secondaryText, fontSize: 11)),
      ],
    ]));
  }

  Widget _strategyHistoryPanel() {
    if (scanHistory.isEmpty) return const SizedBox.shrink();
    final latest = scanHistory.first;
    final previous = scanHistory.length > 1 ? scanHistory[1] : null;
    final counts = Map<String, dynamic>.from(
      latest['strategySignalCounts'] as Map? ?? <String, dynamic>{},
    );
    const labels = <String, String>{
      'ob1d': 'ICT OB 1D', 'ob4h': 'ICT OB 4H', 'fvg': 'FVG',
      'ema': 'EMA', 'rsi': 'RSI', 'volume': 'Volume',
      'liquiditySweep': 'Liquidity Sweep', 'mss': 'MSS',
    };
    final latestScore = (latest['averageScore'] as num?)?.toDouble() ?? 0;
    final previousScore = (previous?['averageScore'] as num?)?.toDouble();
    return panel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Icon(Icons.insights_rounded, color: conditionAccent),
        const SizedBox(width: 8),
        Expanded(child: Text(
          _tr('أداء إشارات الاستراتيجيات','Activité des signaux','Strategy signal activity'),
          style: TextStyle(color: primaryText, fontWeight: FontWeight.bold),
        )),
      ]),
      const SizedBox(height: 7),
      Text(
        _tr('متوسط نقاط آخر فحص: ','Score moyen du dernier scan : ','Latest scan average score: ') +
        latestScore.toStringAsFixed(1) + '/100',
        style: TextStyle(color: primaryText, fontWeight: FontWeight.bold),
      ),
      if (previousScore != null)
        Text(
          _tr('الفحص السابق: ','Scan précédent : ','Previous scan: ') +
          previousScore.toStringAsFixed(1) + '/100',
          style: TextStyle(color: secondaryText, fontSize: 11),
        ),
      const SizedBox(height: 6),
      for (final entry in counts.entries)
        if ((entry.value as num?)?.toInt() != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(children: [
              Expanded(child: Text(labels[entry.key] ?? entry.key, style: TextStyle(color: secondaryText, fontSize: 11))),
              Text((entry.value as num).toInt().toString(),
                style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 11)),
            ]),
          ),
      const SizedBox(height: 5),
      Text(
        _tr('هذه أعداد إشارات ودرجات الفحص، وليست نسب نجاح أو أرباحاً تاريخية.','Ces chiffres représentent l’activité des signaux, pas un taux de réussite ni des profits historiques.','These are signal counts and scan scores, not historical win rates or profits.'),
        style: TextStyle(color: secondaryText, fontSize: 10),
      ),
    ]));
  }

  Widget reportsView() => ListView(padding: const EdgeInsets.fromLTRB(12, 10, 12, 120), children: [
    _pageHeader(Icons.query_stats, _tr('سجل التحليل','Historique d’analyse','Analysis History'), _tr('راجع نتائج الفحص الحالية والسجلات السابقة','Consultez les analyses actuelles et précédentes','Review current results and previous scan history'), accent: const Color(0xFF55B6FF)),
    _strategyHistoryPanel(),
    TextField(
      style: TextStyle(color: primaryText),
      decoration: InputDecoration(
        hintText: _tr('ابحث عن عملة مثل BTCUSDT','Rechercher une paire, ex. BTCUSDT','Search a coin, e.g. BTCUSDT'),
        hintStyle: TextStyle(color: secondaryText),
        prefixIcon: const Icon(Icons.search, color: Color(0xFF55B6FF)),
        filled: true,
        fillColor: darkMode ? const Color(0xFF0A263A) : const Color(0xFFEAF5FF),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(color: const Color(0xFF55B6FF).withOpacity(darkMode ? .7 : .8)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: const BorderSide(color: Color(0xFF55B6FF), width: 1.5),
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: const BorderSide(color: Color(0xFF55B6FF)),
        ),
      ),
      onChanged: (value) => setState(() => reportSearch = value),
    ),
    const SizedBox(height: 8),
    Wrap(spacing: 6, children: [
      for (final frame in [('all', _tr('كل الفريمات','Toutes les unités','All timeframes')), ('1d', '1D'), ('4h', '4H'), ('both', _tr('الفريمين','Les deux unités','Both timeframes'))])
        ChoiceChip(
          label: Text(frame.$2),
          selected: reportFrameFilter == frame.$1,
          onSelected: (_) => setState(() => reportFrameFilter = frame.$1),
          selectedColor: const Color(0xFF55B6FF),
          backgroundColor: darkMode ? const Color(0xFF0A263A) : const Color(0xFFEAF5FF),
          labelStyle: TextStyle(color: primaryText),
          visualDensity: VisualDensity.compact,
        ),
    ]),
    Wrap(spacing: 6, children: [
      for (final period in [('all', _tr('كل الفترات','Toutes les périodes','All periods')), ('7d', _tr('7 أيام','7 jours','7 days')), ('30d', _tr('30 يوماً','30 jours','30 days'))])
        ChoiceChip(
          label: Text(period.$2),
          selected: reportPeriodFilter == period.$1,
          onSelected: (_) => setState(() => reportPeriodFilter = period.$1),
          selectedColor: const Color(0xFF55B6FF),
          backgroundColor: darkMode ? const Color(0xFF0A263A) : const Color(0xFFEAF5FF),
          labelStyle: TextStyle(color: primaryText),
          visualDensity: VisualDensity.compact,
        ),
    ]),
    _reportPanel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Icon(Icons.compare_arrows_rounded, color: const Color(0xFF55B6FF)),
        const SizedBox(width: 8),
        Text(_tr('التغير منذ الفحص السابق','Évolution depuis le scan précédent','Changes since previous scan'),
            style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
      ]),
      const SizedBox(height: 8),
      _scanComparisonPanel(),
    ])),
    _reportPanel(Row(children: [
      Expanded(child: _reportMetric(_tr('الأزواج المفحوصة','Paires analysées','Pairs scanned'), coins.length.toString())),
      Expanded(child: _reportMetric('OB 1D', obZones1D.values.where(isValidZone).length.toString())),
      Expanded(child: _reportMetric('OB 4H', obZones4H.values.where(isValidZone).length.toString())),
    ])),
    _reportPanel(Row(children: [
      Expanded(child: _reportMetric(_tr('عملات بمناطق صالحة','Paires avec zones valides','Coins with valid zones'), displayedCoins.length.toString())),
      Expanded(child: _reportMetric(_tr('عمليات الفحص المحفوظة','Analyses enregistrées','Saved scans'), scanHistory.length.toString())),
    ])),
    _reportPanel(Text('${_tr('آخر فحص','Dernière analyse','Last scan')}: ${_reportDateLabel(lastScanAt?.toIso8601String())}', style: TextStyle(color: secondaryText))),

    _reportPanel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Icon(Icons.donut_small, color: const Color(0xFF55B6FF), size: 19),
        const SizedBox(width: 8),
        Text(_tr('توزيع الفرص حسب الفريم','Répartition par unité','Opportunity breakdown'),
            style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
      ]),
      const SizedBox(height: 9),
      Row(children: [
        Expanded(child: _reportMetric(_tr('1D فقط','1D seul','1D only'), reportDailyOnlyCount.toString())),
        Expanded(child: _reportMetric(_tr('4H فقط','4H seul','4H only'), reportFourHourOnlyCount.toString())),
        Expanded(child: _reportMetric(_tr('الفريمين','Les deux','Both'), reportBothFramesCount.toString())),
      ]),
      const Divider(height: 20),
      _reportCoverageRow(_tr('تغطية مناطق 1D','Couverture 1D','1D zone coverage'),
          obZones1D.values.where(isValidZone).length, coins.length, const Color(0xFFFF6464)),
      _reportCoverageRow(_tr('تغطية مناطق 4H','Couverture 4H','4H zone coverage'),
          obZones4H.values.where(isValidZone).length, coins.length, const Color(0xFF55B6FF)),
      Text(_tr('النسب محسوبة من نتائج الفحص الحالية فقط.','Pourcentages calculés sur le scan actuel.','Percentages use the current scan only.'),
          style: TextStyle(color: secondaryText, fontSize: 10)),
    ])),
    _reportPanel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Icon(Icons.near_me, color: neon, size: 19),
        const SizedBox(width: 8),
        Expanded(child: Text(_tr('أقرب خمس فرص لمناطق OB','Les 5 opportunités les plus proches','Five nearest OB opportunities'),
            style: TextStyle(color: primaryText, fontWeight: FontWeight.bold))),
      ]),
      const SizedBox(height: 6),
      if (reportNearestCoins.isEmpty)
        Text(_tr('لا توجد مناطق صالحة لعرضها حالياً.','Aucune zone valide pour le moment.','No valid zones to display right now.'),
            style: TextStyle(color: secondaryText, fontSize: 12))
      else
        ...reportNearestCoins.map(_reportNearestCoinTile),
      Text(_tr('المسافة الأقل تعني أن السعر أقرب إلى منطقة الطلب؛ وليست توصية دخول بحد ذاتها.',
          'Une distance plus faible signifie que le prix est plus proche de la zone de demande ; ce n’est pas un signal d’entrée.',
          'A smaller distance means price is closer to demand; it is not an entry signal by itself.'),
          style: TextStyle(color: secondaryText, fontSize: 10, height: 1.35)),
    ])),
    _reportPanel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Icon(Icons.warning_amber_rounded, color: Colors.orange, size: 19),
        const SizedBox(width: 8),
        Text(_tr('مناطق مسجلة كمكسورة','Zones marquées comme invalidées','Zones marked as broken'),
            style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
      ]),
      const SizedBox(height: 10),
      Row(children: [
        Expanded(child: _reportMetric('1D', reportBroken1DCount.toString())),
        Expanded(child: _reportMetric('4H', reportBroken4HCount.toString())),
        Expanded(child: _reportMetric(_tr('الإجمالي','Total','Total'),
            (reportBroken1DCount + reportBroken4HCount).toString())),
      ]),
      Text(_tr('هذا العدد يعتمد على علامة Breaker المحفوظة في بيانات التحليل الحالية.',
          'Ce total utilise le statut Breaker enregistré dans l’analyse actuelle.',
          'Counts use the Breaker status stored in the current analysis.'),
          style: TextStyle(color: secondaryText, fontSize: 10)),
    ])),
    Row(children: [
      Expanded(child: ElevatedButton.icon(
        onPressed: filteredReportCoins.isEmpty ? null : _copyReportCsv,
        icon: const Icon(Icons.file_download),
        label: Text(_tr('نسخ CSV','Copier CSV','Copy CSV')),
        style: ElevatedButton.styleFrom(
          backgroundColor: const Color(0xFF55B6FF),
          foregroundColor: const Color(0xFF062033),
          disabledBackgroundColor: darkMode ? const Color(0xFF17364B) : const Color(0xFFD5E9F8),
          disabledForegroundColor: darkMode ? const Color(0xFF8FB8D4) : const Color(0xFF66869D),
        ),
      )),
    ]),
    _reportPanel(ExpansionTile(
      initiallyExpanded: false,
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 8),
      collapsedIconColor: const Color(0xFF55B6FF),
      iconColor: const Color(0xFF55B6FF),
      title: Text(_tr('نتائج الفحص الحالية','Résultats actuels','Current scan results'),
          style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
      children: [
        if (filteredReportCoins.isEmpty)
          Padding(padding: const EdgeInsets.all(12), child: Text(
            _tr('لا توجد عملات تطابق البحث والفلاتر.','Aucune paire ne correspond à la recherche et aux filtres.','No coins match the search and filters.'),
            style: TextStyle(color: secondaryText)))
        else
          ...filteredReportCoins.take(50).map((coin) => _reportPanel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(coin.symbol, style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
              Text('${coin.price} USDT  |  ${_tr('حجم 24 ساعة','Volume 24 h','24h volume')}: ${coin.volume.toStringAsFixed(0)} USDT', style: TextStyle(color: secondaryText)),
              Text.rich(TextSpan(children: [
                TextSpan(
                  text: 'OB 1D: ${obZones1D[coin.symbol]?.distance.toStringAsFixed(2) ?? '--'}%',
                  style: TextStyle(color: primaryText),
                ),
                TextSpan(text: '  |  ', style: TextStyle(color: secondaryText)),
                TextSpan(
                  text: 'OB 4H: ${obZones4H[coin.symbol]?.distance.toStringAsFixed(2) ?? '--'}%',
                  style: TextStyle(color: primaryText),
                ),
              ])),
            ],
          ))),
      ],
    )),
    _reportPanel(Text(_tr('سجل الفحوصات السابقة','Historique des analyses','Previous scan history'), style: TextStyle(color: primaryText, fontWeight: FontWeight.bold))),
    if (filteredReportHistory.isEmpty)
      Padding(padding: const EdgeInsets.all(12), child: Text(_tr('لا توجد فحوصات محفوظة ضمن هذه الفلاتر.','Aucune analyse enregistrée avec ces filtres.','No saved scans match these filters.'), style: TextStyle(color: secondaryText)))
    else
      ...filteredReportHistory.map((record) {
        final savedCoins = (record['coins'] as List<dynamic>? ?? <dynamic>[]);
        return _reportPanel(ExpansionTile(
          tilePadding: EdgeInsets.zero,
          collapsedIconColor: neon,
          iconColor: neon,
          title: Text(_reportDateLabel(record['scannedAt']), style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
          subtitle: Text('${_tr('الأزواج','Paires','Pairs')}: ${record['totalPairs'] ?? 0} | OB 1D: ${record['valid1D'] ?? 0} | OB 4H: ${record['valid4H'] ?? 0} | ${_tr('الفرص','Opportunités','Opportunities')}: ${record['validCoins'] ?? 0}', style: TextStyle(color: secondaryText, fontSize: 11)),
          children: savedCoins.whereType<Map>().where((coin) {
            final query = reportSearch.trim().toUpperCase();
            final symbol = (coin['symbol']?.toString() ?? '').toUpperCase();
            return !isStablecoinSymbol(symbol) && (query.isEmpty || symbol.contains(query));
          }).take(50).map((coin) => ListTile(
            dense: true,
            title: Text(coin['symbol']?.toString() ?? '', style: TextStyle(color: primaryText)),
            subtitle: Text('${_tr('السعر','Prix','Price')}: ${coin['price']} | ${_tr('حجم 24 ساعة','Volume 24 h','24h volume')}: ${coin['volume']} USDT', style: TextStyle(color: secondaryText)),
          )).toList(),
        ));
      }),
  ]);

  Widget _reportMetric(String title, String value) => Column(children: [
    Text(value, style: TextStyle(color: primaryText, fontWeight: FontWeight.bold, fontSize: 20)),
    Text(title, textAlign: TextAlign.center, style: TextStyle(color: secondaryText, fontSize: 11)),
  ]);

  Future<void> _sendTestNotification() async {
    try {
      await PushNotificationService.showTestNotification();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(_tr('تم إرسال إشعار تجريبي إلى هذا الجهاز','Une notification de test a été envoyée à cet appareil','A test notification was sent to this device'))),
      );
      await _restoreNotificationHistory();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(_tr('تعذر إرسال الإشعار التجريبي: $error','Échec de la notification de test : $error','Test notification failed: $error'))),
      );
    }
  }

  Widget _settingsPanel(Widget child) => Container(
    margin: const EdgeInsets.symmetric(vertical: 5),
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: darkMode
            ? const [Color(0xFF24152F), Color(0xFF171020)]
            : const [Color(0xFFFFFAFF), Color(0xFFF3E8FF)],
      ),
      borderRadius: BorderRadius.circular(18),
      border: Border.all(
        color: const Color(0xFFD28BFF).withOpacity(darkMode ? .62 : .48),
        width: 1.1,
      ),
      boxShadow: [
        BoxShadow(
          color: const Color(0xFFD28BFF).withOpacity(darkMode ? .10 : .07),
          blurRadius: 12,
          offset: const Offset(0, 3),
        ),
      ],
    ),
    child: child,
  );

  Widget settingsView() => ListView(padding: const EdgeInsets.fromLTRB(12, 10, 12, 120), children: [
    _pageHeader(Icons.tune, _tr('التخصيص والإعدادات','Personnalisation','Preferences & Settings'), _tr('خصص اللغة والمظهر وتجربة استخدام التطبيق','Personnalisez la langue et l’apparence','Personalize language, appearance and app experience'), accent: const Color(0xFFD28BFF)),
    _settingsPanel(ListTile(
      onTap: _chooseLanguage,
      leading: const Icon(Icons.language, color: const Color(0xFFD28BFF)),
      title: Text(_tr('لغة التطبيق','Langue de l’application','App language'), style: TextStyle(color: primaryText)),
      subtitle: Text(appLanguage == 'ar' ? 'العربية' : appLanguage == 'fr' ? 'Français' : 'English', style: TextStyle(color: secondaryText)),
      trailing: Icon(Icons.chevron_right, color: secondaryText),
    )),
    _settingsPanel(ListTile(
      onTap: _chooseAppearanceMode,
      leading: Icon(appearanceMode == 'system' ? Icons.brightness_auto : darkMode ? Icons.dark_mode : Icons.light_mode, color: const Color(0xFFD28BFF)),
      title: Text(_tr('مظهر التطبيق','Apparence','App appearance'), style: TextStyle(color: primaryText)),
      subtitle: Text(appearanceMode == 'system' ? _tr('تلقائي حسب إعداد الهاتف','Automatique selon le téléphone','Automatic — follows phone') : appearanceMode == 'dark' ? _tr('الوضع الداكن','Mode sombre','Dark mode') : _tr('الوضع الفاتح','Mode clair','Light mode'), style: TextStyle(color: secondaryText)),
      trailing: Icon(Icons.chevron_right, color: secondaryText),
    )),
    _settingsPanel(ListTile(
      leading: const Icon(Icons.notifications_active_outlined, color: const Color(0xFFD28BFF)),
      title: Text(_tr('اختبار الإشعارات','Tester les notifications','Test notifications'), style: TextStyle(color: primaryText, fontWeight: FontWeight.bold)),
      subtitle: Text(_tr('أرسل إشعاراً تجريبياً للتحقق من ظهوره على الهاتف','Envoyez une notification de test pour vérifier son affichage','Send a test notification to check that it appears on this phone'), style: TextStyle(color: secondaryText)),
      trailing: Icon(Icons.send_rounded, color: const Color(0xFFD28BFF)),
      onTap: _sendTestNotification,
    )),
    _settingsPanel(ListTile(
      leading: const Icon(Icons.sync, color: const Color(0xFFD28BFF)),
      title: Text(_tr('مصدر بيانات السوق','Source des données du marché','Market data source'), style: TextStyle(color: primaryText)),
      subtitle: Text('Binance Spot API', style: TextStyle(color: secondaryText)),
    )),
    _settingsPanel(ListTile(
      leading: const Icon(Icons.info_outline, color: const Color(0xFFD28BFF)),
      title: Text('Smart Alert Hunter V2', style: TextStyle(color: primaryText)),
      subtitle: Text(_tr('نسخة تجريبية — لا تنفذ صفقات ولا تضمن الأرباح','Version expérimentale — n’exécute pas de transactions et ne garantit aucun profit','Experimental version — does not execute trades or guarantee profits'), style: TextStyle(color: secondaryText)),
    )),
  ]);

  Widget _bottomNavigationItem({
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onTap,
    bool transparent = false,
  }) {
    final inactiveColor = secondaryText;
    final selectedTextColor = primaryText;
    final selectedIconColor = selectedTab == 3 || selectedTab == 6
        ? (darkMode ? const Color(0xFFFFDDE1) : const Color(0xFF9F3448))
        : selectedTab == 5
            ? (darkMode ? Colors.white : const Color(0xFF63358A))
            : selectedTab == 4
                ? (darkMode ? Colors.white : const Color(0xFF12466B))
                : (darkMode ? const Color(0xFFE7FFEC) : const Color(0xFF16713A));
    final selectedGradient = selectedTab == 3 || selectedTab == 6
        ? (darkMode ? const [Color(0xFF8E3548), Color(0xFF57202E)] : const [Color(0xFFFFE0E4), Color(0xFFFFCBD2)])
        : selectedTab == 5
            ? (darkMode ? const [Color(0xFF7544A0), Color(0xFF48266B)] : const [Color(0xFFF0DFFF), Color(0xFFE2C8FF)])
            : selectedTab == 4
                ? (darkMode ? const [Color(0xFF247DB8), Color(0xFF15527E)] : const [Color(0xFFDDF0FF), Color(0xFFC4E3FF)])
                : (darkMode ? const [Color(0xFF168B43), Color(0xFF07552B)] : const [Color(0xFFDDF1E1), Color(0xFFC4E5CC)]);
    final selectedBorder = selectedTab == 3 || selectedTab == 6
        ? (darkMode ? const Color(0xFFE47B8B) : const Color(0xFFD88996))
        : selectedTab == 5
            ? (darkMode ? const Color(0xFFD28BFF) : const Color(0xFFC58BEE))
            : selectedTab == 4
                ? (darkMode ? const Color(0xFF55B6FF) : const Color(0xFF80C8FF))
                : (darkMode ? const Color(0xFF39C968) : const Color(0xFF9BCBA5));
    final selectedGlow = selectedTab == 3 || selectedTab == 6
        ? const Color(0xFFC94F62)
        : selectedTab == 5
            ? const Color(0xFFD28BFF)
            : selectedTab == 4
                ? const Color(0xFF55B6FF)
                : (darkMode ? const Color(0xFF22C55E) : const Color(0xFF5A9B69));
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(28),
            onTap: onTap,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              height: 68,
              decoration: BoxDecoration(
                gradient: selected
                    ? LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: selectedGradient,
                      )
                    : null,
                color: selected
                    ? null
                    : (darkMode
                        ? const Color(0x00102018)
                        : const Color(0x00FFFFFF)),
                borderRadius: BorderRadius.circular(28),
                border: selected
                    ? Border.all(
                        color: selectedBorder,
                        width: 1.1,
                      )
                    : null,
                boxShadow: selected
                    ? [
                        BoxShadow(
                          color: selectedGlow.withOpacity(darkMode ? .18 : .10),
                          blurRadius: darkMode ? 14 : 9,
                          spreadRadius: 0,
                          offset: const Offset(0, 2),
                        ),
                      ]
                    : const [],
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    icon,
                    size: 27,
                    color: selected ? selectedIconColor : inactiveColor,
                  ),
                  const SizedBox(height: 3),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: selected ? selectedTextColor : inactiveColor,
                      fontSize: 11.5,
                      fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Color _pageAccentForTab() {
    switch (selectedTab) {
      case 1: return const Color(0xFFB58CFF);
      case 2: return const Color(0xFFFFB547);
      case 3: return const Color(0xFFC94F62);
      case 4: return const Color(0xFF55B6FF);
      case 5: return const Color(0xFFD28BFF);
      case 6: return const Color(0xFF42C7D8);
      default: return conditionAccent;
    }
  }

  @override
  Widget build(BuildContext context) {
    final headerAccent = _pageAccentForTab();
    final pages = [
      homeView(),
      conditionsView(),
      resultsView(),
      alertsView(),
      reportsView(),
      settingsView(),
      notificationHistoryView(),
    ];
    return Directionality(textDirection: appLanguage == 'ar' ? TextDirection.rtl : TextDirection.ltr, child: WillPopScope(
      onWillPop: _handleSystemBack,
      child: Scaffold(
      backgroundColor: pageBackground,
      appBar: null,
      body: SafeArea(
        top: false,
        bottom: false,
        child: Stack(children: [
          Positioned.fill(
            child: IgnorePointer(
              child: CustomPaint(painter: _TradingBackdropPainter(darkMode, _pageAccentForTab())),
            ),
          ),
          IndexedStack(index: selectedTab, children: pages),
          Positioned(
            top: 0,
            left: 12,
            right: 12,
            child: SafeArea(top: true, bottom: false, child: _fixedTopBanner()),
          ),
          if (selectedTab != 2)
            Positioned(
              left: 12,
              right: 12,
              bottom: 8,
              child: SafeArea(
                top: false,
                child: SizedBox(
                  height: 84,
                  child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                  decoration: BoxDecoration(
                    // Fully opaque surface keeps the same floating navigation design without showing content through it.
                    color: selectedTab == 3 || selectedTab == 6
                        ? (darkMode ? const Color(0xFF2B1720) : const Color(0xFFFFF2F3))
                        : selectedTab == 5
                            ? (darkMode ? const Color(0xFF1B1025) : const Color(0xFFFBF6FF))
                            : selectedTab == 4
                                ? (darkMode ? const Color(0xFF071D2D) : const Color(0xFFF4FAFF))
                                : (darkMode ? const Color(0xFF001A0B) : const Color(0xFFF4FAF5)),
                    borderRadius: BorderRadius.circular(34),
                    border: Border.all(
                      color: selectedTab == 3 || selectedTab == 6
                          ? const Color(0xFFC94F62).withOpacity(darkMode ? .82 : .72)
                          : selectedTab == 5
                              ? const Color(0xFFD28BFF).withOpacity(darkMode ? .82 : .72)
                              : selectedTab == 4
                                  ? const Color(0xFF55B6FF).withOpacity(darkMode ? .82 : .72)
                                  : (darkMode ? const Color(0xFF238D45).withOpacity(.78) : const Color(0xFF79A989).withOpacity(.82)),
                      width: 1.15,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: (selectedTab == 3 || selectedTab == 6
                            ? const Color(0xFFC94F62)
                            : selectedTab == 5
                                ? const Color(0xFFD28BFF)
                                : selectedTab == 4
                                    ? const Color(0xFF55B6FF)
                                    : const Color(0xFF20D653)).withOpacity(darkMode ? .08 : .06),
                        blurRadius: 12,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                  child: Row(
                    children: [
                      _bottomNavigationItem(
                        icon: Icons.home_rounded,
                        label: _tr('الرئيسية', 'Accueil', 'Home'),
                        selected: selectedTab == 0,
                        onTap: () => _navigateToTab(0),
                        transparent: true,
                      ),
                      _bottomNavigationItem(
                        icon: Icons.notifications_rounded,
                        label: _tr('التنبيهات', 'Alertes', 'Alerts'),
                        selected: selectedTab == 3 || selectedTab == 6,
                        onTap: () => _navigateToTab(3),
                        transparent: true,
                      ),
                      _bottomNavigationItem(
                        icon: Icons.bar_chart_rounded,
                        label: _tr('التقارير', 'Rapports', 'Reports'),
                        selected: selectedTab == 4,
                        onTap: () => _navigateToTab(4),
                        transparent: true,
                      ),
                      _bottomNavigationItem(
                        icon: Icons.settings_rounded,
                        label: _tr('الإعدادات', 'Paramètres', 'Settings'),
                        selected: selectedTab == 5,
                        onTap: () => _navigateToTab(5),
                        transparent: true,
                      ),
                    ],
                  ),
                  ),
                ),
              ),
            ),
        ]),
      ),

    )));
  }
}



class _GeometricWavesPainter extends CustomPainter {
  final bool darkMode;

  const _GeometricWavesPainter(this.darkMode);

  @override
  void paint(Canvas canvas, Size size) {
    final waveA = Paint()
      ..color = (darkMode ? const Color(0xFF2ACB69) : const Color(0xFF7EAA88)).withOpacity(darkMode ? .15 : .19)
      ..style = PaintingStyle.fill;
    final waveB = Paint()
      ..color = (darkMode ? const Color(0xFF75E99A) : const Color(0xFF5F9670)).withOpacity(darkMode ? .10 : .13)
      ..style = PaintingStyle.fill;
    final outline = Paint()
      ..color = (darkMode ? const Color(0xFF7AF0A0) : const Color(0xFF4C8B5E)).withOpacity(.22)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1;

    final first = Path()
      ..moveTo(0, size.height * .58)
      ..cubicTo(size.width * .24, size.height * .35, size.width * .40, size.height * .82, size.width * .68, size.height * .55)
      ..cubicTo(size.width * .82, size.height * .40, size.width * .91, size.height * .45, size.width, size.height * .30)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(first, waveA);

    final second = Path()
      ..moveTo(0, size.height * .78)
      ..cubicTo(size.width * .22, size.height * .55, size.width * .48, size.height * .96, size.width * .72, size.height * .70)
      ..cubicTo(size.width * .84, size.height * .57, size.width * .92, size.height * .65, size.width, size.height * .50)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(second, waveB);

    final topArc = Path()
      ..moveTo(0, size.height * .24)
      ..cubicTo(size.width * .24, size.height * .02, size.width * .47, size.height * .42, size.width * .73, size.height * .18)
      ..cubicTo(size.width * .86, size.height * .07, size.width * .94, size.height * .14, size.width, size.height * .04);
    canvas.drawPath(topArc, outline);

    final lowerArc = Path()
      ..moveTo(0, size.height * .88)
      ..cubicTo(size.width * .28, size.height * .64, size.width * .50, size.height * 1.04, size.width * .78, size.height * .78)
      ..cubicTo(size.width * .88, size.height * .68, size.width * .95, size.height * .75, size.width, size.height * .63);
    canvas.drawPath(lowerArc, outline);

    final dotPaint = Paint()..color = outline.color;
    for (var i = 0; i < 7; i++) {
      final x = size.width * (.10 + i * .13);
      final y = size.height * (.18 + (i.isEven ? .05 : .0));
      canvas.drawCircle(Offset(x, y), 1.8, dotPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _GeometricWavesPainter oldDelegate) => oldDelegate.darkMode != darkMode;
}

class _MiniMarketArtwork extends CustomPainter {
  final Color accent;
  const _MiniMarketArtwork({required this.accent});

  @override
  void paint(Canvas canvas, Size size) {
    final line = Paint()
      ..color = accent.withOpacity(.75)
      ..strokeWidth = 1.6
      ..style = PaintingStyle.stroke;
    final fill = Paint()..color = accent.withOpacity(.18);
    final points = <Offset>[
      Offset(2, size.height * .72),
      Offset(size.width * .25, size.height * .57),
      Offset(size.width * .43, size.height * .64),
      Offset(size.width * .64, size.height * .30),
      Offset(size.width * .92, size.height * .18),
    ];
    final path = Path()..moveTo(points.first.dx, points.first.dy);
    for (final point in points.skip(1)) {
      path.lineTo(point.dx, point.dy);
    }
    canvas.drawPath(path, line);
    for (var i = 0; i < 4; i++) {
      final x = size.width * (.18 + i * .20);
      final top = size.height * (.35 + (i % 2) * .10);
      final bottom = size.height * (.80 - (i % 2) * .06);
      canvas.drawLine(Offset(x, top - 5), Offset(x, bottom + 4), line);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset(x, (top + bottom) / 2), width: 6, height: 13),
          const Radius.circular(2),
        ),
        fill,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MiniMarketArtwork oldDelegate) => oldDelegate.accent != accent;
}

class _TradingBackdropPainter extends CustomPainter {
  final bool darkMode;
  final Color accent;

  const _TradingBackdropPainter(this.darkMode, this.accent);

  @override
  void paint(Canvas canvas, Size size) {
    if (!darkMode) return;

    final grid = Paint()
      ..color = accent.withOpacity(.045)
      ..strokeWidth = .6;
    for (var i = 1; i < 8; i++) {
      final y = size.height * i / 8;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    for (var i = 1; i < 6; i++) {
      final x = size.width * i / 6;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), grid);
    }

    const count = 22;
    for (var i = 0; i < count; i++) {
      final x = size.width * (i + .5) / count;
      final y = size.height * (.10 + ((i * 7) % 17) / 100);
      final bullish = i % 4 != 0;
      final color = bullish
          ? accent.withOpacity(.12)
          : accent.withOpacity(.075);
      final wick = Paint()
        ..color = color
        ..strokeWidth = 1.1;
      final body = Paint()..color = color;
      canvas.drawLine(Offset(x, y - 12), Offset(x, y + 12), wick);
      canvas.drawRect(
        Rect.fromCenter(
          center: Offset(x, y),
          width: 5,
          height: bullish ? 12 : 8,
        ),
        body,
      );
    }

    final chart = Path()
      ..moveTo(0, size.height * .91)
      ..cubicTo(
        size.width * .22, size.height * .82,
        size.width * .31, size.height * .96,
        size.width * .48, size.height * .87,
      )
      ..cubicTo(
        size.width * .66, size.height * .77,
        size.width * .78, size.height * .86,
        size.width, size.height * .69,
      );
    final chartPaint = Paint()
      ..color = accent.withOpacity(.11)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    canvas.drawPath(chart, chartPaint);
  }

  @override
  bool shouldRepaint(covariant _TradingBackdropPainter oldDelegate) =>
      oldDelegate.darkMode != darkMode || oldDelegate.accent != accent;
}