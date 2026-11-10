import 'dart:async';

import 'package:bloat/app/preferences_writer.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:flutter_test/flutter_test.dart';

class _Store extends AppPreferencesStore {
  final attempts = <AppPreferences>[];
  final saved = <AppPreferences>[];
  Future<void> Function(AppPreferences)? beforeWrite;

  @override
  Future<void> write(AppPreferences value) async {
    attempts.add(value);
    await beforeWrite?.call(value);
    saved.add(value);
  }
}

void main() {
  testWidgets('rapid layout changes persist only the newest snapshot', (
    tester,
  ) async {
    final store = _Store();
    final writer = PreferencesWriter(store);
    addTearDown(writer.dispose);
    writer.schedule(const AppPreferences(sidebarWidth: 290));
    await tester.pump(const Duration(milliseconds: 100));
    writer.schedule(const AppPreferences(sidebarWidth: 310));
    await tester.pump(const Duration(milliseconds: 99));
    expect(store.attempts, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    expect(store.saved.single.sidebarWidth, 310);
    writer.schedule(const AppPreferences(sidebarWidth: 310));
    await tester.pump(const Duration(milliseconds: 250));
    expect(store.attempts, hasLength(1));
  });

  testWidgets('checked flush waits for updates admitted during an older save', (
    tester,
  ) async {
    final oldWrite = Completer<void>(), newWrite = Completer<void>();
    final store = _Store()
      ..beforeWrite = (value) =>
          value.sidebarWidth == 290 ? oldWrite.future : newWrite.future;
    final writer = PreferencesWriter(store);
    addTearDown(writer.dispose);
    writer.schedule(const AppPreferences(sidebarWidth: 290));
    var flushed = false;
    final saving = writer.flush().then((_) => flushed = true);
    writer.schedule(const AppPreferences(sidebarWidth: 300));
    writer.schedule(const AppPreferences(sidebarWidth: 310));
    oldWrite.complete();
    await tester.pump();
    expect(flushed, isFalse);
    expect(store.attempts.map((value) => value.sidebarWidth), [290, 310]);
    newWrite.complete();
    await saving;
    expect(flushed, isTrue);
    expect(store.saved.last.sidebarWidth, 310);
  });

  testWidgets('a failed older save retains the newest snapshot for retry', (
    tester,
  ) async {
    final blocked = Completer<void>();
    final store = _Store()..beforeWrite = (_) => blocked.future;
    final writer = PreferencesWriter(store);
    addTearDown(writer.dispose);
    writer.schedule(const AppPreferences(sidebarWidth: 290));
    final failed = expectLater(writer.flush(), throwsStateError);
    writer.schedule(const AppPreferences(sidebarWidth: 310));
    blocked.completeError(StateError('Storage unavailable'));
    await failed;
    expect(store.saved, isEmpty);
    expect(writer.warning, contains('could not be saved'));
    store.beforeWrite = null;
    await writer.flush();
    expect(store.saved.single.sidebarWidth, 310);
    expect(writer.warning, isNull);
  });

  testWidgets('an empty flush cannot acknowledge a subsequently queued save', (
    tester,
  ) async {
    final blocked = Completer<void>();
    final store = _Store()..beforeWrite = (_) => blocked.future;
    final writer = PreferencesWriter(store);
    addTearDown(writer.dispose);
    final empty = writer.flush();
    writer.schedule(const AppPreferences(sidebarWidth: 310));
    var flushed = false;
    final saving = writer.flush().then((_) => flushed = true);
    await empty;
    await tester.pump();
    expect(flushed, isFalse);
    expect(store.attempts.single.sidebarWidth, 310);
    blocked.complete();
    await saving;
    expect(store.saved.single.sidebarWidth, 310);
  });

  testWidgets('disposal prevents a late UI callback scheduling another save', (
    tester,
  ) async {
    final store = _Store();
    final writer = PreferencesWriter(store);
    writer.schedule(const AppPreferences(sidebarWidth: 290));
    writer.dispose();
    writer.schedule(const AppPreferences(sidebarWidth: 310));
    await tester.pump(const Duration(seconds: 1));
    expect(store.attempts, isEmpty);
  });

  testWidgets(
    'disposal preserves an active checked flush without notifying UI',
    (tester) async {
      final blocked = Completer<void>();
      final store = _Store()..beforeWrite = (_) => blocked.future;
      final writer = PreferencesWriter(store);
      var notifications = 0;
      writer.addListener(() => notifications++);
      writer.schedule(const AppPreferences(sidebarWidth: 290));
      final saving = writer.flush();
      writer.schedule(const AppPreferences(sidebarWidth: 310));
      writer.dispose();
      blocked.complete();
      await saving;
      expect(store.saved.map((value) => value.sidebarWidth), [290, 310]);
      expect(notifications, 0);
    },
  );
}
