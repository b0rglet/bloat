import 'package:bloat/core/appearance.dart';

import 'dart:async';
import 'dart:typed_data';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/media/attachment_view.dart';
import 'package:bloat/features/media/media_history_view.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'media_history_widget_test.dart' show GalleryFake;
import 'support/glass_finders.dart';
import 'thread_panes_test.dart' show settleController;

class SidebarMediaFake extends GalleryFake {
  MediaHistoryPage page = MediaHistoryPage(
    items: [
      ChatMessage(
        id: 'photo',
        eventId: r'$photo',
        senderId: '@alex:test',
        senderName: 'Alex',
        body: 'Studio palette.png',
        timestamp: DateTime(2026, 11, 4),
        threadRootId: r'$thread',
        attachment: const Attachment(
          name: 'Studio palette.png',
          mime: 'image/png',
          size: 1433600,
          image: true,
          encrypted: true,
        ),
      ),
      ChatMessage(
        id: 'document',
        eventId: r'$document',
        senderId: '@maya:test',
        senderName: 'Maya',
        body: 'Project notes.pdf',
        timestamp: DateTime(2026, 11, 3),
        attachment: const Attachment(
          name: 'Project notes.pdf',
          mime: 'application/pdf',
          size: 245760,
          image: false,
          encrypted: true,
        ),
      ),
    ],
    scanned: 100,
    nextBatch: 'older',
  );
  final download = Completer<Uint8List>();
  @override
  Future<MediaHistoryPage> roomMedia(String room, {String? from}) async => page;
  @override
  Future<Uint8List> downloadAttachment(String room, String id) async {
    downloads++;
    return download.future;
  }
}

class _SaveDesktop extends DesktopServices {
  @override
  bool get filesAvailable => true;

  String? savedName;
  Uint8List? savedBytes;
  @override
  Future<bool> saveAttachment(
    String name,
    Uint8List bytes, {
    int? viewId,
  }) async {
    savedName = name;
    savedBytes = bytes;
    return true;
  }
}

void main() {
  testWidgets('disabling inline images discards a pending gallery preview', (
    tester,
  ) async {
    final backend = SidebarMediaFake();
    final main = ChatController(backend);
    Future<void> show(bool previews) => tester.pumpWidget(
      BloatApplication(
        theme: bloatTheme(
          Brightness.dark,
          preferences: AppearancePreferences(showInlineImages: previews),
        ),
        home: MediaHistoryView(controller: main, room: firstRoom),
      ),
    );
    await show(false);
    await tester.pumpAndSettle();
    expect(backend.downloads, 0);
    expect(find.text('Studio palette.png'), findsOneWidget);
    expect(find.text('Alex · Thread'), findsOneWidget);
    expect(find.text('2026-11-04 00:00:00'), findsOneWidget);
    await show(true);
    await tester.pump();
    expect(backend.downloads, 1);
    await show(false);
    await tester.pump();
    backend.download.complete(Uint8List(1));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    expect(find.textContaining('Could not load the attachment'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await settleController(tester, main.dispose());
  });

  testWidgets(
    'a long sender cannot clip a sidebar timestamp at large text sizes',
    (tester) async {
      tester.view.physicalSize = const Size(320, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      for (final known in [true, false]) {
        final message = ChatMessage(
          id: 'timestamp',
          senderId: '@sender:test',
          senderName:
              'A very long sender name that should not hide the date ' * 5,
          body: 'File.txt',
          timestamp: DateTime(2025, 4, 3, 13, 10, 45),
          timestampKnown: known,
          attachment: const Attachment(
            name: 'File.txt',
            mime: 'text/plain',
            size: 1,
            image: false,
            encrypted: true,
          ),
        );
        await tester.pumpWidget(
          BloatApplication(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(1.8)),
              child: child!,
            ),
            home: Align(
              alignment: Alignment.topLeft,
              child: MediaHistoryTile(message: message, load: null),
            ),
          ),
        );
        final label = find.text(known ? '2025-04-03 13:10:45' : 'Unknown time');
        expect(label, findsOneWidget);
        expect(
          tester.renderObject<RenderParagraph>(label).didExceedMaxLines,
          isFalse,
        );
        final bounds = tester.getRect(label);
        expect(bounds.left, greaterThanOrEqualTo(0));
        expect(bounds.right, lessThanOrEqualTo(320));
        expect(bounds.bottom, lessThanOrEqualTo(600));
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'sidebar actions save original bytes and reveal the source message',
    (tester) async {
      final desktop = _SaveDesktop();
      final file = SidebarMediaFake().page.items.last.attachment!;
      final bytes = Uint8List.fromList([1, 2, 3]);
      var revealed = false;
      await tester.pumpWidget(
        BloatApplication(
          home: Center(
            child: SizedBox(
              width: 320,
              child: AttachmentView.sidebar(
                attachment: file,
                status: SendStatus.sent,
                load: () async => bytes,
                attribution: 'Maya · Nov 3',
                desktop: desktop,
                onShowMessage: () => revealed = true,
              ),
            ),
          ),
        ),
      );
      await tester.tap(findGlassTooltip('Save attachment'));
      await tester.pumpAndSettle();
      expect(desktop.savedName, file.name);
      expect(desktop.savedBytes, same(bytes));
      await tester.tap(findGlassTooltip('Show message'));
      await tester.pumpAndSettle();
      expect(revealed, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'narrow sidebar keeps pagination reachable with large text and long file names',
    (tester) async {
      tester.view.physicalSize = const Size(320, 540);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = SidebarMediaFake();
      final original = backend.page.items.first;
      backend.page = MediaHistoryPage(
        items: List.generate(
          20,
          (index) => ChatMessage(
            id: 'photo-$index',
            eventId: '\$photo-$index',
            senderId: original.senderId,
            senderName: 'Someone with a particularly long display name',
            body: original.body,
            timestamp: original.timestamp,
            authenticity: MessageAuthenticity.unverifiedIdentity,
            attachment: const Attachment(
              name: 'A very long attachment filename that must wrap without pushing the controls outside the sidebar.png',
              mime: 'image/png',
              size: 1433600,
              image: true,
              encrypted: true,
            ),
          ),
        ),
        scanned: 100,
        nextBatch: 'older',
      );
      final main = ChatController(backend);
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(
            Brightness.dark,
            preferences: const AppearancePreferences(showInlineImages: false),
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(1.8)),
            child: child!,
          ),
          home: MediaHistoryView(controller: main, room: firstRoom),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Sender identity was not verified for this message'),
        findsNothing,
      );
      expect(
        findGlassTooltip('Sender identity was not verified for this message'),
        findsWidgets,
      );
      final before = tester.getRect(findGlassTooltip('Earlier'));
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -400));
      await tester.pumpAndSettle();
      expect(tester.getRect(findGlassTooltip('Earlier')), before);
      expect(before.bottom, lessThanOrEqualTo(540));
      expect(backend.downloads, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
    },
  );
}
