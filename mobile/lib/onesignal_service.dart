import 'package:flutter/foundation.dart';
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
