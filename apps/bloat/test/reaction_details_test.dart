import 'package:bloat/core/reaction_details_backend.dart';
import 'package:bloat/features/timeline/reaction_details_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

import 'maintenance_widget_test.dart' show open, frames;

class _Reactions implements ReactionDetailsBackend {
  final cursors = <String?>[];
  @override
  Future<ReactionDetailsPage> reactionDetails(
    String room,
    String row, {
    String? from,
  }) async {
    cursors.add(from);
    final start = from == null ? 0 : int.parse(from);
    final end = (start + 200).clamp(0, 2020);
    return ReactionDetailsPage(
      participants: [
        for (var i = start; i < end; i++)
          ReactionParticipant(
            key: 'reaction-${i ~/ 20}',
            senderId: '@sender-${i % 20}:test',
          ),
      ],
      total: 2020,
      nextCursor: end == 2020 ? null : '$end',
    );
  }
}

void main() {
  testWidgets('reaction details page through every key and participant', (
    tester,
  ) async {
    final backend = _Reactions();
    await open(
      tester,
      ReactionDetailsDialog(
        backend: backend,
        roomId: '!room:test',
        rowId: 'row',
      ),
    );
    expect(find.text('2020 reactions · page 1'), findsOneWidget);
    for (var i = 0; i < 10; i++) {
      await tester.tap(find.text('Next'));
      await frames(tester);
    }
    expect(backend.cursors, [null, for (var i = 1; i <= 10; i++) '${i * 200}']);
    expect(find.text('reaction-100'), findsWidgets);
    await tester.tap(find.text('Previous'));
    await frames(tester);
    expect(find.text('reaction-90'), findsWidgets);
  });
}
