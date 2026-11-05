/// Real-OS inspection only: debug builds with DESKTOP_SERVICES_ACCEPTANCE=1.
library;

import 'package:flutter/services.dart';

class DesktopTestProbe {
  Future<void> holdNextResponse() =>
      const MethodChannel('dev.slopbot.desktop_services/methods')
          .invokeMethod<void>('testHoldResponse');
  Future<bool> releaseResponse() async =>
      (await const MethodChannel('dev.slopbot.desktop_services/methods')
          .invokeMethod<bool>('testReleaseResponse'))!;
  const DesktopTestProbe();
  Future<void> pendingUntilDisposed() =>
      const MethodChannel('dev.slopbot.desktop_services/methods')
          .invokeMethod<void>('testPending');
  Future<Map> state(String scope) async =>
      (await const MethodChannel('dev.slopbot.desktop_services/methods')
          .invokeMethod<Map>('testState', {'scope': scope}))!;
}
