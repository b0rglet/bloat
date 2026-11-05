import 'dart:async';
import 'dart:typed_data';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/media/attachment_view.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'conversation_inspector_test.dart' show InspectorBackend;
import 'media_history_test.dart' show PagedMediaFake;
import 'support/glass_finders.dart';
import 'thread_panes_test.dart' show settleController;

class GalleryFake extends InspectorBackend
    implements MediaHistoryBackend, MediaBackend {
  final history = PagedMediaFake();
  int downloads = 0;
  @override
  Future<MediaHistoryPage> roomMedia(String room, {String? from}) =>
      history.roomMedia(room, from: from);
  @override
  Future<Uint8List> downloadAttachment(String room, String id) async {
    downloads++;
    return Uint8List(1);
  }

  @override
  Future<void> sendAttachment(
    String room,
    String name,
    String mime,
    Uint8List bytes,
  ) async {}
}

void main() {
  testWidgets(
    'gallery paginates beyond loaded rows and preserves files on failure',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = GalleryFake();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      backend.publish(main, 'Active chat');
      main.showInspector(ConversationInspectorPage.media);
      await tester.pumpWidget(
        BloatApplication(
          home: DesktopShell(
            controller: main,
            onLogout: () async {},
            onToggleTheme: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('file-0.bin'), findsOneWidget);
      expect(
        main.timeline.value.messages.any((m) => m.id == 'media-0'),
        isFalse,
      );
      expect(backend.downloads, 0);
      await tester.tap(findGlassTooltip('Earlier'));
      await tester.pumpAndSettle();
      expect(find.text('file-1.bin'), findsOneWidget);
      expect(find.text('file-0.bin'), findsNothing);
      main.showInspector(ConversationInspectorPage.details);
      await tester.pumpAndSettle();
      main.showInspector(ConversationInspectorPage.media);
      await tester.pumpAndSettle();
      expect(find.text('file-1.bin'), findsOneWidget);
      expect(backend.history.calls, [null, '1']);
      backend.history.fail = true;
      await tester.tap(findGlassTooltip('Earlier'));
      await tester.pumpAndSettle();
      expect(find.text('file-1.bin'), findsOneWidget);
      expect(find.text('Offline. Try again.'), findsOneWidget);
      backend.history.fail = false;
      await tester.tap(find.text('Retry loading media'));
      await tester.pumpAndSettle();
      expect(find.text('file-2.bin'), findsOneWidget);
      await tester.tap(find.text('Newest'));
      await tester.pumpAndSettle();
      expect(find.text('file-0.bin'), findsOneWidget);
      expect(backend.downloads, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
    },
  );

  testWidgets(
    'disabling previews ignores an in-flight download before decoding',
    (tester) async {
      final pending = Completer<Uint8List>();
      var downloads = 0;
      Future<void> show(bool auto) => tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: AttachmentView(
              attachment: const Attachment(
                name: 'picture.png',
                mime: 'image/png',
                size: 100,
                image: true,
                encrypted: true,
              ),
              status: SendStatus.sent,
              autoPreview: auto,
              load: () {
                downloads++;
                return pending.future;
              },
            ),
          ),
        ),
      );
      await show(true);
      expect(downloads, 1);
      await show(false);
      pending.complete(Uint8List(1));
      await tester.pump();
      expect(find.byType(Image), findsNothing);
      expect(
        find.textContaining('Could not load the attachment'),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
