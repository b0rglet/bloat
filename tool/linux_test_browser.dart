// Stands in for the desktop's web browser in tool/test_linux_browser.dart.
//
// The private test desktop maps http and https to a launcher script that
// passes whether the driver had marked the UI ready when the browser was
// spawned. Before that (the attempt the test cancels), it behaves like a user
// who closes the browser. Afterwards it completes the provider's real login
// form over loopback HTTP and opens the returned callback with `gio open`,
// which launches Bloat's own desktop entry exactly as a browser redirect would.
// It never prints the callback, which carries an authorization code.
import 'dart:io';

import 'oauth_browser.dart';

Future<void> main(List<String> arguments) async {
  final state = Platform.environment['BLOAT_TEST_BROWSER_STATE'];
  if (state == null ||
      arguments.length != 2 ||
      !const ['before', 'after'].contains(arguments.first)) {
    stderr.writeln(
      'Usage: BLOAT_TEST_BROWSER_STATE=dir linux_test_browser.dart before|after URL',
    );
    exit(2);
  }
  void record(String name, String value) =>
      File('$state/$name').writeAsStringSync('$value\n', mode: FileMode.append);
  // The launcher script records the phase when it is spawned; Dart startup is
  // slow enough to observe a later ready marker.
  record('opened', arguments.first);
  if (arguments.first == 'before') {
    record('closed', 'launched before the UI was ready');
    return;
  }
  try {
    final password = File('$state/password').readAsStringSync().trim();
    final callback = await browserLogin(arguments.last, password);
    final opened = await Process.run('gio', ['open', callback]);
    record(
      opened.exitCode == 0 ? 'completed' : 'failed',
      'gio ${opened.exitCode}',
    );
  } on OAuthBrowserFailure catch (error) {
    // Fixed messages without URLs, codes or credentials.
    record('failed', error.message);
    exit(1);
  } catch (error) {
    record('failed', error.runtimeType.toString());
    exit(1);
  }
}
