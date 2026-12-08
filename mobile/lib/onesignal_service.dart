import 'package:flutter/foundation.dart';
import 'package:onesignal_flutter/onesignal_flutter.dart';

/// OneSignal integration for TRKE1.
/// onesignal:managed v1
class OneSignalService {
  OneSignalService._();

  static const String _appId = 'f1988546-3c4f-45b6-9b0f-a51e9366f713';
  static bool _initialized = false;
  static bool _subscriptionIdLogged = false;

  static Future<void> initialize() async {
    if (_initialized) return;

    OneSignal.initialize(_appId);
    _initialized = true;

    if (kDebugMode) {
      _observePushSubscription();
    }

    // The operating system displays its permission prompt only when needed.
    await OneSignal.Notifications.requestPermission(false);
  }

  static void _observePushSubscription() {
    OneSignal.User.pushSubscription.addObserver((state) {
      _logSubscriptionId(state.current.id);
    });

    // Read immediately as well, in case registration completed before observer setup.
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

  static Future<bool> requestPermission() {
    return OneSignal.Notifications.requestPermission(false);
  }

  static void optIn() {
    OneSignal.User.pushSubscription.optIn();
  }

  static void optOut() {
    OneSignal.User.pushSubscription.optOut();
  }
}
