import 'dart:convert';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Requests navigation to the alerts area when a notification is opened.
final ValueNotifier<int?> openAlertsFromNotification = ValueNotifier<int?>(null);
/// Contains the symbol to copy after a notification is opened.
final ValueNotifier<String?> notificationSymbolToCopy = ValueNotifier<String?>(null);

const String _historyKey = 'smart_alert_notification_history';

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  await Firebase.initializeApp();
  await PushNotificationService.saveRemoteMessage(message);
}

class PushNotificationService {
  PushNotificationService._();

  static final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();

  static const AndroidNotificationChannel _channel = AndroidNotificationChannel(
    'smart_alert_hunter_alerts',
    'Smart Alert Hunter alerts',
    description: 'Notifications about watched Order Block zones.',
    importance: Importance.high,
  );

  static Future<void> initialize() async {
    try {
      await Firebase.initializeApp();
      FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

      const settings = InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(),
      );
      await _localNotifications.initialize(
        settings,
        onDidReceiveNotificationResponse: (response) {
          final symbol = response.payload?.trim().toUpperCase();
          openAlertsFromNotification.value = 3;
          if (symbol != null && symbol.isNotEmpty) {
            notificationSymbolToCopy.value = symbol;
          }
        },
      );

      final androidPlugin = _localNotifications
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.createNotificationChannel(_channel);

      final messaging = FirebaseMessaging.instance;
      await messaging.requestPermission(alert: true, badge: true, sound: true);

      final token = await messaging.getToken();
      await _saveToken(token);
      messaging.onTokenRefresh.listen(_saveToken);

      FirebaseMessaging.onMessage.listen(_showForegroundNotification);
      FirebaseMessaging.onMessageOpenedApp.listen(_handleOpenedMessage);

      final initialMessage = await messaging.getInitialMessage();
      if (initialMessage != null) {
        await saveRemoteMessage(initialMessage);
        _notifyOpened(initialMessage);
      }
    } catch (error, stackTrace) {
      debugPrint('Push notification initialization failed: $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  static void _notifyOpened(RemoteMessage message) {
    openAlertsFromNotification.value = 3;
    final symbol = _extractSymbol(message.data);
    if (symbol.isNotEmpty) notificationSymbolToCopy.value = symbol;
  }

  static Future<void> _handleOpenedMessage(RemoteMessage message) async {
    await saveRemoteMessage(message);
    _notifyOpened(message);
  }

  static String _extractSymbol(Map<String, dynamic> data) {
    final raw = (data['symbol'] ?? data['coin'] ?? data['asset'] ?? '').toString();
    final symbol = raw.trim().toUpperCase();
    if (symbol.isNotEmpty && RegExp(r'^[A-Z0-9._-]{2,24}$').hasMatch(symbol)) {
      return symbol;
    }
    return '';
  }

  static Future<void> saveRemoteMessage(RemoteMessage message) async {
    final title = message.notification?.title ??
        message.data['title']?.toString() ?? 'Smart Alert Hunter';
    final body = message.notification?.body ??
        message.data['body']?.toString() ?? '';
    await _saveHistoryEntry(
      title: title,
      body: body,
      symbol: _extractSymbol(message.data),
      receivedAt: (message.sentTime ?? DateTime.now()).toIso8601String(),
      id: message.messageId ?? message.hashCode.toString(),
    );
  }

  static Future<void> _saveHistoryEntry({
    required String title,
    required String body,
    required String symbol,
    required String receivedAt,
    required String id,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final existing = prefs.getString(_historyKey);
      final history = existing == null
          ? <Map<String, dynamic>>[]
          : (jsonDecode(existing) as List)
              .whereType<Map>()
              .map((item) => Map<String, dynamic>.from(item))
              .toList();
      if (history.any((item) => item['id'] == id)) return;
      history.add({
        'id': id,
        'title': title,
        'body': body,
        'symbol': symbol,
        'receivedAt': receivedAt,
      });
      history.sort((a, b) => (b['receivedAt'] ?? '')
          .toString().compareTo((a['receivedAt'] ?? '').toString()));
      if (history.length > 500) history.removeRange(500, history.length);
      await prefs.setString(_historyKey, jsonEncode(history));
    } catch (error) {
      debugPrint('Unable to save notification history: $error');
    }
  }

  static Future<void> showTestNotification() async {
    final now = DateTime.now();
    const title = 'تنبيه تداول';
    const body = 'USUALUSDT  |  ICT Bullish OB 1D  |  تم استلام الإشعار التجريبي بنجاح';
    await _localNotifications.show(
      now.microsecondsSinceEpoch.remainder(1 << 31),
      title,
      body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channel.id,
          _channel.name,
          channelDescription: _channel.description,
          importance: Importance.high,
          priority: Priority.high,
          icon: '@drawable/ic_notification',
          largeIcon: const DrawableResourceAndroidBitmap('@drawable/notification_large_icon'),
          styleInformation: const BigTextStyleInformation(
            'USUALUSDT  |  ICT Bullish OB 1D  |  تم استلام الإشعار التجريبي بنجاح',
            contentTitle: 'تنبيه تداول',
          ),
        ),
        iOS: const DarwinNotificationDetails(),
      ),
    );
    await _saveHistoryEntry(
      title: title,
      body: body,
      symbol: '',
      receivedAt: now.toIso8601String(),
      id: 'local-test-${now.microsecondsSinceEpoch}',
    );
  }

  static Future<void> _saveToken(String? token) async {
    if (token == null || token.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('smart_alert_fcm_device_token', token);
  }

  static Future<void> _showForegroundNotification(RemoteMessage message) async {
    final notification = message.notification;
    final title = notification?.title ?? message.data['title']?.toString();
    final body = notification?.body ?? message.data['body']?.toString();
    if (title == null && body == null) return;

    await saveRemoteMessage(message);
    await _localNotifications.show(
      message.hashCode,
      title ?? 'Smart Alert Hunter',
      body ?? 'لديك تنبيه جديد',
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channel.id,
          _channel.name,
          channelDescription: _channel.description,
          importance: Importance.high,
          priority: Priority.high,
          icon: '@drawable/ic_notification',
          largeIcon: const DrawableResourceAndroidBitmap('@drawable/notification_large_icon'),
          styleInformation: BigTextStyleInformation(
            body ?? 'اقترب السعر من منطقة الطلب',
            contentTitle: title ?? 'تنبيه تداول',
          ),
        ),
        iOS: const DarwinNotificationDetails(),
      ),
      payload: _extractSymbol(message.data),
    );
  }
}
