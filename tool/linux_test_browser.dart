// Stands in for the desktop's web browser in tool/test_linux_browser.dart.
//
// The private test desktop maps http and https to a launcher script that
// passes whether the driver had marked the UI ready when the browser was
// spawned. Before that (the attempt the test cancels), it behaves like a user
// who closes the browser. Afterwards it completes the provider's real login
// form over loopback HTTP and opens the returned callback through the desktop
// handler, as a real browser would: by default through GIO, like Firefox, so
// the code stays out of process arguments; with BLOAT_TEST_BROWSER_OPENER set
// to xdg-open, through xdg-open, like Chromium-family browsers. It never logs
// the callback.
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'oauth_browser.dart';

bool _openCallback(String callback) => using((arena) {
  final gio = DynamicLibrary.open('libgio-2.0.so.0');
  final busGet = gio
      .lookupFunction<
        Pointer<Void> Function(Int32, Pointer<Void>, Pointer<Void>),
        Pointer<Void> Function(int, Pointer<Void>, Pointer<Void>)
      >('g_bus_get_sync');
  final launch = gio
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Pointer<Void>, Pointer<Void>),
        int Function(Pointer<Utf8>, Pointer<Void>, Pointer<Void>)
      >('g_app_info_launch_default_for_uri');
  final flush = gio
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Void>, Pointer<Void>),
        int Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)
      >('g_dbus_connection_flush_sync');
  final unref = gio
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('g_object_unref');
  const sessionBus = 2; // G_BUS_TYPE_SESSION
  final bus = busGet(sessionBus, nullptr, nullptr);
  if (bus == nullptr) return false;
  try {
    return launch(callback.toNativeUtf8(allocator: arena), nullptr, nullptr) !=
            0 &&
        flush(bus, nullptr, nullptr) != 0;
  } finally {
    unref(bus);
  }
});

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
    final opened =
        Platform.environment['BLOAT_TEST_BROWSER_OPENER'] == 'xdg-open'
        ? (await Process.run('xdg-open', [callback])).exitCode == 0
        : _openCallback(callback);
    record(
      opened ? 'completed' : 'failed',
      opened ? 'callback dispatched' : 'desktop dispatch failed',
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
