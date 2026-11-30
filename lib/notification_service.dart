import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Opens the Alerts tab when a push or local notification is tapped.
final ValueNotifier<int?> openAlertsFromNotification = ValueNotifier<int?>(null);

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  await Firebase.initializeApp();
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
        onDidReceiveNotificationResponse: (_) {
          openAlertsFromNotification.value = 3;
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
      FirebaseMessaging.onMessageOpenedApp.listen((_) {
        openAlertsFromNotification.value = 3;
      });

      final initialMessage = await messaging.getInitialMessage();
      if (initialMessage != null) {
        openAlertsFromNotification.value = 3;
      }
    } catch (error, stackTrace) {
      // The scanner remains usable if push setup is unavailable on this device.
      debugPrint('Push notification initialization failed: $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  /// Sends a local test notification to verify Android permission and channel setup.
  static Future<void> showTestNotification() async {
    await _localNotifications.show(
      20261130,
      'Smart Alert Hunter',
      'تم اختبار الإشعارات بنجاح. التطبيق قادر على عرض التنبيهات على الهاتف.',
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channel.id,
          _channel.name,
          channelDescription: _channel.description,
          importance: Importance.high,
          priority: Priority.high,
          icon: '@mipmap/ic_launcher',
        ),
        iOS: const DarwinNotificationDetails(),
      ),
      payload: 'notification_test',
    );
  }

  /// Gets the current device token for a Firebase Console test message.
  static Future<String?> getFcmToken() async {
    try {
      final token = await FirebaseMessaging.instance.getToken();
      await _saveToken(token);
      return token;
    } catch (error) {
      debugPrint('Unable to get FCM token: $error');
      return null;
    }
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
          icon: '@mipmap/ic_launcher',
        ),
        iOS: const DarwinNotificationDetails(),
      ),
      payload: message.data['symbol']?.toString(),
    );
  }
}
