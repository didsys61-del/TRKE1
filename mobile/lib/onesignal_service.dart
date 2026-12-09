import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:onesignal_flutter/onesignal_flutter.dart';

/// OneSignal integration for TRKE1.
class OneSignalService {
  OneSignalService._();

  static const String _appId = 'f1988546-3c4f-45b6-9b0f-a51e9366f713';
  static bool _initialized = false;
  static bool _subscriptionIdLogged = false;

  static Future<void> initialize() async {
    if (_initialized) return;

    try {
      OneSignal.initialize(_appId);
      OneSignal.Notifications.addForegroundWillDisplayListener((event) {
        // Respect this device's local notification and sound preferences.
        unawaited(_playForegroundAlert(event.notification.additionalData));
      });
      _initialized = true;

      if (kDebugMode) {
        _observePushSubscription();
      }
    } catch (error, stackTrace) {
      // Push setup must never prevent the core tracking app from opening.
      debugPrint('OneSignal initialization failed: $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  static Future<void> _playForegroundAlert(Map<String, dynamic>? data) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool('driver_notifications_enabled') ?? true)) return;
      if (!(prefs.getBool('driver_alert_sound') ?? true)) return;
      final tone = (data?['tone'] ?? 'alert').toString();
      await SystemSound.play(tone == 'click' ? SystemSoundType.click : SystemSoundType.alert);
    } catch (error) {
      debugPrint('TRKE1 foreground notification sound failed: $error');
    }
  }

  static void _observePushSubscription() {
    OneSignal.User.pushSubscription.addObserver((state) {
      _logSubscriptionId(state.current.id);
    });
    _logSubscriptionId(OneSignal.User.pushSubscription.id);
  }

  static void _logSubscriptionId(String? subscriptionId) {
    if (!kDebugMode ||
        _subscriptionIdLogged ||
        subscriptionId == null ||
        subscriptionId.isEmpty ||
        subscriptionId.startsWith('local-')) {
      return;
    }

    _subscriptionIdLogged = true;
    debugPrint('OneSignal push subscription registered: $subscriptionId');
  }

  static Future<void> setIdentity(Map<String, dynamic> user) async {
    try {
      await initialize();
      final id = (user['id'] ?? '').toString().trim();
      final role = (user['role'] ?? '').toString().trim();
      if (id.isEmpty || (role != 'driver' && role != 'manager')) return;
      OneSignal.login(id);
      OneSignal.User.addTags({'trke1_role': role, 'trke1_active': 'true'});
    } catch (error, stackTrace) {
      debugPrint('OneSignal identity sync failed: $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  static Future<void> clearIdentity() async {
    try { await OneSignal.logout(); }
    catch (error) { debugPrint('OneSignal logout failed: $error'); }
  }

  static Future<bool> requestPermission() async {
    try {
      return await OneSignal.Notifications.requestPermission(false);
    } catch (error, stackTrace) {
      debugPrint('OneSignal permission request failed: $error');
      debugPrintStack(stackTrace: stackTrace);
      return false;
    }
  }

  static void optIn() {
    try {
      OneSignal.User.pushSubscription.optIn();
    } catch (error) {
      debugPrint('OneSignal opt-in failed: $error');
    }
  }

  static void optOut() {
    try {
      OneSignal.User.pushSubscription.optOut();
    } catch (error) {
      debugPrint('OneSignal opt-out failed: $error');
    }
  }
}
