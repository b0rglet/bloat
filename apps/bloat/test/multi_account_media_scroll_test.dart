import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/rooms/room_dialogs.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'conversation_inspector_test.dart' show InspectorBackend;
import 'support/generic_platform.dart';

class _LoadedMediaBackend extends InspectorBackend {
  _LoadedMediaBackend(this.userId);
  @override
  final String userId;
  final files = List.generate(
    30,
    (index) => ChatMessage(
      id: 'file-$index',
      eventId: '\$file-$index',
      senderId: '@peer:test',
      senderName: 'Peer',
      body: 'File $index',
      timestamp: DateTime(2026, 1, 1, 0, index),
      attachment: Attachment(
        name: 'File $index.txt',
        mime: 'text/plain',
        size: 10,
        image: false,
        encrypted: true,
      ),
    ),
  );

  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      Stream.value(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: files,
        ),
      );

  @override
  Future<bool> loadEarlier(int subscriptionId) async => false;
}

class _PagedMediaBackend extends _LoadedMediaBackend
    implements MediaHistoryBackend {
  _PagedMediaBackend(super.userId);

  @override
  Future<MediaHistoryPage> roomMedia(String roomId, {String? from}) async =>
      MediaHistoryPage(items: files, scanned: files.length);
}

class _InspectorScrollBackend extends _LoadedMediaBackend {
  _InspectorScrollBackend() : super('@alice:test') {
    overviewPage = ThreadOverviewPage([
      for (var index = 0; index < 30; index++)
        ThreadOverviewEntry(
          root: ThreadMessagePreview(
            eventId: '\$thread-$index',
            senderName: 'Peer',
            body: 'Thread $index',
            timestamp: DateTime(2026),
          ),
          replyCount: 1,
        ),
    ]);
  }

  static final room = ChatRoom(
    id: firstRoom.id,
    name: firstRoom.name,
    topic: List.filled(60, 'Room topic').join('\n'),
  );

  @override
  Stream<RoomListUpdate> watchRooms() => Stream.value(
    RoomListUpdate(rooms: [room], status: ConnectionStatus.online),
  );
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'room details do not inherit the thread list scroll position',
    (tester) async {
      tester.view.physicalSize = const Size(1320, 820);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      });
      await tester.pumpWidget(
        BloatApp(initialBackend: _InspectorScrollBackend()),
      );
      await tester.pumpAndSettle();
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      await controller.selectRoom(_InspectorScrollBackend.room);
      controller.showThreads();
      await tester.pumpAndSettle();
      final threads = find.descendant(
        of: find.byKey(const ValueKey('thread-overview')),
        matching: find.byType(ListView),
      );
      await tester.drag(threads, const Offset(0, -350));
      await tester.pumpAndSettle();
      expect(
        tester
            .state<ScrollableState>(
              find.descendant(of: threads, matching: find.byType(Scrollable)),
            )
            .position
            .pixels,
        greaterThan(100),
      );
      controller.showInspector(ConversationInspectorPage.details);
      await tester.pumpAndSettle();
      expect(
        tester
            .state<ScrollableState>(
              find
                  .descendant(
                    of: find.byType(RoomDetailsDialog),
                    matching: find.byType(Scrollable),
                  )
                  .first,
            )
            .position
            .pixels,
        0,
        reason: 'Opening room details must start at its own heading',
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final paged in [false, true]) {
    genericTestWidgets(
      '${paged ? 'paged' : 'loaded'} media scroll positions belong to each account',
      (tester) async {
        tester.view.physicalSize = const Size(1320, 820);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        });
        final first = paged
            ? _PagedMediaBackend('@alice:test')
            : _LoadedMediaBackend('@alice:test');
        final second = paged
            ? _PagedMediaBackend('@bob:test')
            : _LoadedMediaBackend('@bob:test');
        await tester.pumpWidget(BloatApp(initialBackends: [first, second]));
        await tester.pumpAndSettle();
        final navigation = tester
            .widget<DesktopShell>(find.byType(DesktopShell))
            .navigation!;
        for (final account in navigation.accounts) {
          await account.controller!.selectRoom(firstRoom);
          account.controller!.showInspector(ConversationInspectorPage.media);
        }
        await tester.pumpAndSettle();
        Finder media() => find.byKey(
          paged
              ? PageStorageKey((
                  'media-page',
                  navigation.active!.userId,
                  firstRoom.id,
                  1,
                ))
              : PageStorageKey((
                  'shared-media',
                  navigation.active!.userId,
                  firstRoom.id,
                )),
        );
        ScrollPosition position() => tester
            .state<ScrollableState>(
              find.descendant(of: media(), matching: find.byType(Scrollable)),
            )
            .position;
        expect(media(), findsOneWidget);
        expect(position().pixels, 0);
        await tester.drag(media(), const Offset(0, -350));
        await tester.pumpAndSettle();
        final firstOffset = position().pixels;
        expect(firstOffset, greaterThan(100));

        navigation.selectAccount(second.userId);
        await tester.pumpAndSettle();
        expect(position().pixels, 0, reason: 'Bob has not scrolled this room');
        await tester.drag(media(), const Offset(0, -600));
        await tester.pumpAndSettle();
        final secondOffset = position().pixels;
        expect(secondOffset, greaterThan(firstOffset + 100));

        navigation.selectAccount(first.userId);
        await tester.pumpAndSettle();
        expect(position().pixels, closeTo(firstOffset, .01));
        navigation.selectAccount(second.userId);
        await tester.pumpAndSettle();
        expect(position().pixels, closeTo(secondOffset, .01));
        expect(tester.takeException(), isNull);
      },
    );
  }
}
