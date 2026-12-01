import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Syncs this anonymous installation's alert preferences and FCM token.
/// No service-account credentials or privileged Firebase keys are stored in the app.
class FirebaseCloudSyncService {
  FirebaseCloudSyncService._();

  static String? _uid;
  static String? _deviceId;

  // Use the existing named Firestore database configured in this project.
  static FirebaseFirestore get _firestore => FirebaseFirestore.instanceFor(
        app: Firebase.app(),
        databaseId: 'default',
      );

  static Future<void> initialize() async {
    try {
      final auth = FirebaseAuth.instance;
      final user = auth.currentUser ?? (await auth.signInAnonymously()).user;
      if (user == null) throw StateError('Anonymous Firebase sign-in returned no user.');
      _uid = user.uid;

      final prefs = await SharedPreferences.getInstance();
      var deviceId = prefs.getString('smart_alert_firebase_device_id');
      if (deviceId == null || deviceId.isEmpty) {
        final random = Random.secure();
        deviceId = List<int>.generate(24, (_) => random.nextInt(256))
            .map((value) => value.toRadixString(16).padLeft(2, '0'))
            .join();
        await prefs.setString('smart_alert_firebase_device_id', deviceId);
      }
      _deviceId = deviceId;

      await _registerToken(await FirebaseMessaging.instance.getToken());
      FirebaseMessaging.instance.onTokenRefresh.listen((token) {
        _registerToken(token);
      });
    } catch (error, stackTrace) {
      // Push notifications remain available even if cloud preference sync is not configured yet.
      debugPrint('Firebase cloud sync initialization failed: $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  static Future<void> _registerToken(String? token) async {
    final uid = _uid;
    final deviceId = _deviceId;
    if (uid == null || deviceId == null || token == null || token.isEmpty) return;

    await _firestore
        .collection('users')
        .doc(uid)
        .collection('devices')
        .doc(deviceId)
        .set({
      'fcmToken': token,
      'active': true,
      'platform': defaultTargetPlatform.name,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  static Future<void> syncSettings({
    required bool continuousMonitoringEnabled,
    required List<String> enabledSymbols,
    required Map<String, dynamic> filters,
  }) async {
    final uid = _uid;
    if (uid == null) return;

    try {
      await _firestore.collection('users').doc(uid).set({
        'continuousObMonitoringEnabled': continuousMonitoringEnabled,
        'enabledAlertSymbols': enabledSymbols.toSet().toList()..sort(),
        'filters': filters,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (error) {
      debugPrint('Unable to sync Smart Alert Hunter preferences: $error');
    }
  }
}
