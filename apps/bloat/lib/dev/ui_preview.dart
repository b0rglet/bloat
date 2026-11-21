import '../core/read_state.dart';
import '../core/room_management_backend.dart';
import '../core/models.dart';
import '../core/maintenance_backend.dart';

// Local UI inspection. This entry point never restores a real account.
import 'dart:io';

import '../app/native_widgets.dart';

import '../app/bloat_app.dart';
import '../core/appearance.dart';
import '../core/preview_backend.dart';
import '../core/workspace.dart';
import '../platform/macos_app_windows.dart';

class _DesktopPreview extends PreviewBackend
    implements WorkspaceBackend, ReadStateBackend, CachedSearchBackend {
  @override
  Future<RoomChange> advanceReadState(
    String roomId,
    String seen,
    String? fullyRead,
    bool sharePublic,
  ) async => const RoomChange(revision: 0);
  @override
  Future<RoomChange> setRoomUnread(String roomId, bool unread) async =>
      const RoomChange(revision: 0);
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) => Stream.value(
    const CachedSearchSnapshot(
      results: [],
      scannedEvents: 0,
      scannedRooms: 0,
      complete: true,
      limited: false,
    ),
  );
  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      super
          .watchTimeline(roomId, subscriptionId)
          .map(
            (batch) => TimelineBatch(
              subscriptionId: batch.subscriptionId,
              sequence: batch.sequence,
              messages: [
                ...batch.messages,
                ChatMessage(
                  id: 'preview-queued',
                  senderId: userId,
                  senderName: 'you',
                  body: 'This message is queued while offline.',
                  timestamp: DateTime(2026, 10, 31, 9, 24),
                  isOwn: true,
                  status: SendStatus.pending,
                ),
              ],
            ),
          );
  @override
  WorkspaceSnapshot get initialWorkspace => WorkspaceSnapshot(
    selectedRoomId: '!preview-0:local.preview',
    appearance: AppearancePreferences(
      palette: BloatPalette.fromStoredName(
        Platform.environment['BLOAT_UI_PALETTE'],
      ),
    ),
  );
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {}
}

Future<void> main() async {
  if (Platform.environment['BLOAT_UI_PREVIEW'] != '1') {
    throw StateError('Use the local UI preview runner.');
  }
  WidgetsFlutterBinding.ensureInitialized();
  final windows = await openAppWindows();
  final app = BloatApp(initialBackend: _DesktopPreview(), windows: windows);
  if (windows == null) {
    runApp(app);
  } else {
    runWidget(app);
  }
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => debugPrint('BLOAT_UI_PREVIEW_READY $pid'),
  );
}
