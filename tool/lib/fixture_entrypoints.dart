import 'dart:convert';

// Retained strings from the development and integration entrypoints. Both
// desktop packagers reject these in the compiled Dart application image.
const fixtureMarkers = [
  'BLOAT_RETENTION_',
  'BLOAT_SLEEP_',
  'BLOAT_HISTORY_',
  'BLOAT_NOTIFICATION_LIFECYCLE',
  'BLOAT_NOTIFICATION_LOCK_SCREEN',
  'BLOAT_GROWTH_',
  'BLOAT_ALPHA_UPGRADE_',
  'BLOAT_STARTUP_',
  'BLOAT_IDLE_',
  'BLOAT_SCALE_',
  'BLOAT_UI_PREVIEW_',
  'BLOAT_TEST_',
  'BLOAT_PROFILE_',
  'BLOAT_BROWSER_UI_READY',
  'BLOAT_THREAD_',
  'BLOAT_NOTIFICATION_ACCEPTANCE',
  'dev.slopbot.bloat/quit_probe',
  'BLOAT_MACOS_QUIT_',
  'BLOAT_WINDOWING_',
  'BLOAT_WINDOWS_',
  'BLOAT_LINUX_WINDOWS_',
  'IntegrationTestWidgetsFlutterBinding',
];

bool containsFixtureEntrypoint(List<int> bytes) =>
    fixtureMarkers.any((marker) => _containsBytes(bytes, utf8.encode(marker)));

bool _containsBytes(List<int> bytes, List<int> target) {
  for (var i = 0; i <= bytes.length - target.length; i++) {
    var matches = true;
    for (var j = 0; j < target.length; j++) {
      if (bytes[i + j] != target[j]) {
        matches = false;
        break;
      }
    }
    if (matches) return true;
  }
  return false;
}
