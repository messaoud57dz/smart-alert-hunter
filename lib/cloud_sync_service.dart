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
  static Map<String, dynamic>? _pendingSettings;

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

      try {
        await _registerToken(await FirebaseMessaging.instance.getToken());
        FirebaseMessaging.instance.onTokenRefresh.listen((token) {
          _registerToken(token);
        });
      } catch (error, stackTrace) {
        debugPrint('FCM token registration failed: $error');
        debugPrintStack(stackTrace: stackTrace);
      }

      // Preferences may have been restored before Firebase Authentication finished.
      // Flush the latest snapshot now that the anonymous UID is available.
      await _flushPendingSettings();
    } catch (error, stackTrace) {
      // Push notifications remain available even if cloud sync is not configured yet.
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
    final snapshot = <String, dynamic>{
      'continuousObMonitoringEnabled': continuousMonitoringEnabled,
      'enabledAlertSymbols': enabledSymbols.toSet().toList()..sort(),
      'filters': Map<String, dynamic>.from(filters),
      'updatedAt': FieldValue.serverTimestamp(),
    };
    _pendingSettings = snapshot;

    final uid = _uid;
    if (uid == null) {
      debugPrint('Firebase settings queued until anonymous sign-in completes.');
      return;
    }
    await _writeSettings(uid, snapshot);
  }

  static Future<void> _flushPendingSettings() async {
    final uid = _uid;
    final snapshot = _pendingSettings;
    if (uid == null || snapshot == null) return;
    await _writeSettings(uid, snapshot);
  }

  static Future<void> _writeSettings(
    String uid,
    Map<String, dynamic> snapshot,
  ) async {
    try {
      await _firestore.collection('users').doc(uid).set(
        snapshot,
        SetOptions(merge: true),
      );
      if (identical(_pendingSettings, snapshot)) {
        _pendingSettings = null;
      }
      debugPrint('Smart Alert Hunter preferences synced to Firestore.');
    } catch (error, stackTrace) {
      debugPrint('Unable to sync Smart Alert Hunter preferences: $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }
}
