import 'dart:io';

/// A disposed SDK client can still be releasing SQLite handles on its runtime.
Future<void> deleteFixtureStore(Directory directory) async {
  final elapsed = Stopwatch()..start();
  while (true) {
    try {
      await directory.delete(recursive: true);
      return;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows ||
          error.osError?.errorCode != 32 ||
          elapsed.elapsed >= const Duration(seconds: 15)) {
        rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
}
