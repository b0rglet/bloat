import 'dart:async';
import 'dart:io';

import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

// Run only in a private D-Bus session whose disposable login keyring is locked
// and can show a prompt (BLOAT_LOCKED_KEYRING=1, `--locked --prompter`). The
// vault read waits for an unlock prompt that this test never answers; other
// desktop calls must still complete meanwhile.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'a pending keyring unlock does not stall other desktop calls',
    (tester) async {
      final vault = SessionVault(
        namespace: 'bloat.locked-keyring.${secureRandomHex(8)}',
      );
      // In the fresh keyring, the first read stores the plugin's import
      // receipt in the locked login collection, which raises the prompt. An
      // unlocked collection settles the read with a value, and a lock that no
      // prompter can show settles it with an error.
      String? settled;
      unawaited(
        vault.read().then(
          (_) => settled = 'with a value',
          onError: (Object error) => settled = 'with ${error.runtimeType}',
        ),
      );
      final watch = Stopwatch()..start();
      final status = await const DesktopServices().status().timeout(
        const Duration(seconds: 10),
      );
      expect(status.permission, isNotEmpty);
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
      await Future<void>.delayed(const Duration(seconds: 5));
      expect(
        settled,
        isNull,
        reason:
            'The vault read settled $settled instead of waiting for the '
            'unlock prompt, so the keyring was not locked behind a pending '
            'prompt and this test did not exercise it.',
      );
    },
    skip:
        !Platform.isLinux ||
        Platform.environment['BLOAT_LOCKED_KEYRING'] != '1',
  );
}
