import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/core/scroll_anchor.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/message_history_backend.dart';

import 'chat_controller_test.dart' show ControlledBackend, firstRoom;

class WorkspaceTestBackend extends ControlledBackend
    implements WorkspaceBackend {
  WorkspaceTestBackend([this.initialWorkspace = const WorkspaceSnapshot()]);
  @override
  final WorkspaceSnapshot initialWorkspace;
  WorkspaceSnapshot? saved;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    saved = value;
  }
}

class _PresenceBackend extends WorkspaceTestBackend implements PresenceBackend {
  _PresenceBackend([super.initialWorkspace]);
  final shared = <bool>[];
  @override
  Future<void> setSharePresence(bool share) async => shared.add(share);
}

void main() {
  test(
    'online status is not shared until turned on, and stays chosen',
    () async {
      final backend = _PresenceBackend();
      final first = ChatController(backend)..start();
      // Each session starts offline; the controller says so at once.
      expect(backend.shared, [false]);
      expect(first.sharePresence.value, isFalse);
      first.setSharePresence(true);
      expect(backend.shared, [false, true]);
      await first.dispose();
      expect(backend.saved!.sharePresence, isTrue);

      final reopened = _PresenceBackend(
        WorkspaceSnapshot.fromJson(backend.saved!.toJson()),
      );
      final second = ChatController(reopened)..start();
      addTearDown(second.dispose);
      expect(second.sharePresence.value, isTrue);
      expect(reopened.shared, [true]);
      // Saved before the setting existed: off.
      expect(
        WorkspaceSnapshot.fromJson(const WorkspaceSnapshot().toJson())
            .sharePresence,
        isFalse,
      );
    },
  );

  test(
    'a new controller restores the selected room, draft, and shared layout',
    () async {
      final backend = WorkspaceTestBackend();
      final first = ChatController(backend)..start();
      await first.selectRoom(firstRoom);
      first.saveAppearance(
        const AppearancePreferences(
          palette: BloatPalette.orange,
          reduceTransparency: true,
          reduceMotion: true,
          showMessageDates: false,
          showMessageSeconds: false,
          clockFormat: ClockFormat.twelveHour,
        ),
      );
      const anchor = ScrollAnchor(
        messageId: 'row',
        eventId: r'$event',
        top: -4,
        pixels: 900,
      );
      first.saveScrollAnchor(firstRoom.id, anchor);
      first.saveDraft(firstRoom.id, 'Unsent across a restart');
      first.saveLayout(usernameWidth: 203, sidebarWidth: 305);
      await first.dispose();
      final reopened = WorkspaceTestBackend(
        WorkspaceSnapshot.fromJson(backend.saved!.toJson()),
      );
      final second = ChatController(reopened)..start();
      await Future<void>.delayed(Duration.zero);
      expect(second.selection.value?.id, firstRoom.id);
      expect(second.draftFor(firstRoom.id), 'Unsent across a restart');
      expect(second.workspace.usernameWidth, 203);
      expect(second.workspace.sidebarWidth, 305);
      expect(second.workspace.scrollAnchors[firstRoom.id], anchor);
      expect(second.workspace.appearance.palette, BloatPalette.orange);
      expect(second.workspace.appearance.reduceTransparency, isTrue);
      expect(second.workspace.appearance.reduceMotion, isTrue);
      expect(second.workspace.appearance.showMessageDates, isFalse);
      expect(second.workspace.appearance.showMessageSeconds, isFalse);
      expect(second.workspace.appearance.clockFormat, ClockFormat.twelveHour);
      await second.dispose();
    },
  );
  test(
    'an acknowledged enqueue persists the cleared draft before returning',
    () async {
      final backend = WorkspaceTestBackend(
        WorkspaceSnapshot(drafts: {firstRoom.id: 'Send me'}),
      );
      final controller = ChatController(backend);
      await controller.sendText(firstRoom.id, 'Send me');
      expect(backend.saved?.drafts, isEmpty);
      expect(controller.draftFor(firstRoom.id), isEmpty);
      await controller.dispose();
    },
  );
}
