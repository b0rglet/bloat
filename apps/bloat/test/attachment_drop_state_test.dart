import 'package:bloat/core/attachment_drop_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('destination changes reject delayed drops, including a return to the same target', () {
    final state = AttachmentDropState(context: 'owner');
    state.updateTarget('room');
    final room = state.current!;
    expect(
      state.accepts(target: 'room', context: room.context, epoch: room.epoch),
      isTrue,
    );
    state.updateTarget('thread');
    expect(
      state.accepts(target: 'thread', context: room.context, epoch: room.epoch),
      isFalse,
    );
    state.updateTarget('room');
    expect(
      state.accepts(target: 'room', context: room.context, epoch: room.epoch),
      isFalse,
    );
    final current = state.current!;
    state.updateTarget('room');
    expect(
      state.current,
      same(current),
      reason: 'Unchanged focus preserves an accepted drop.',
    );
    expect(
      state.accepts(
        target: 'room',
        context: current.context,
        epoch: current.epoch,
      ),
      isTrue,
    );
    state.dispose();
  });

  test(
    'logout invalidation and another account reject old drop completions',
    () {
      final old = AttachmentDropState(context: 'old-account');
      old.updateTarget('same-room');
      final captured = old.current!;
      old.invalidate();
      expect(old.current, isNull);
      expect(
        old.accepts(
          target: 'same-room',
          context: captured.context,
          epoch: captured.epoch,
        ),
        isFalse,
      );
      final next = AttachmentDropState(context: 'new-account');
      next.updateTarget('same-room');
      expect(
        next.accepts(
          target: 'same-room',
          context: captured.context,
          epoch: captured.epoch,
        ),
        isFalse,
      );
      old.dispose();
      next.dispose();
    },
  );
}
