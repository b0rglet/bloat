import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/workspace.dart';

void main() {
  test(
    'older writes cannot overwrite newer typing; closing flushes pending state',
    () async {
      final gate = Completer<void>();
      final saved = <WorkspaceSnapshot>[];
      final writer = WorkspaceWriter((value) async {
        await gate.future;
        saved.add(value);
      });
      writer.update(const WorkspaceSnapshot(drafts: {'room': 'first'}));
      final writing = writer.flush();
      writer.update(const WorkspaceSnapshot(drafts: {'room': 'latest'}));
      gate.complete();
      await writing;
      await writer.close();
      expect(saved.last.drafts['room'], 'latest');
    },
  );
  testWidgets('a failed save remains visible and retries the latest state', (
    tester,
  ) async {
    var fail = true;
    WorkspaceSnapshot? saved;
    final writer = WorkspaceWriter((value) async {
      if (fail) throw StateError('disk unavailable');
      saved = value;
    });
    writer.update(const WorkspaceSnapshot(drafts: {'room': 'unsent'}));
    await tester.pump(const Duration(milliseconds: 250));
    expect(writer.warning.value, contains('could not be saved'));
    expect(saved, isNull);
    writer.update(const WorkspaceSnapshot(drafts: {'room': 'latest typing'}));
    fail = false;
    await tester.pump(const Duration(seconds: 4));
    expect(saved?.drafts['room'], 'latest typing');
    expect(writer.warning.value, isNull);
    await writer.close();
  });
}
