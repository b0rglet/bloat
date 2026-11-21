import 'dart:async';
import 'dart:io';

import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

// Run only in a private D-Bus session whose disposable login keyring is locked
// (BLOAT_LOCKED_KEYRING=1). The vault read waits for an unlock prompt that this
// test never answers; other desktop calls must still complete meanwhile.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'a pending keyring unlock does not stall other desktop calls',
    (tester) async {
      final vault = SessionVault(
        namespace: 'bloat.locked-keyring.${secureRandomHex(8)}',
      );
      unawaited(vault.read().then((_) {}, onError: (Object _) {}));
      final watch = Stopwatch()..start();
      final status = await const DesktopServices().status().timeout(
        const Duration(seconds: 10),
      );
      expect(status.permission, isNotEmpty);
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    },
    skip:
        !Platform.isLinux ||
        Platform.environment['BLOAT_LOCKED_KEYRING'] != '1',
  );
}
