import 'dart:async';
import 'dart:convert';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/media/image_viewer.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend;

class _Images extends ControlledBackend
    implements MediaBackend, RevisionedMediaBackend, ImageThumbnailBackend {
  final pixels = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
  );
  final thumbnail = Completer<Uint8List?>();
  final requests = <(String, String, String, String)>[];
  @override
  Future<Uint8List?> replyImageThumbnail(
    String room,
    String event,
    String revision,
  ) {
    requests.add(('thumbnail', room, event, revision));
    return thumbnail.future;
  }

  @override
  Future<Uint8List> downloadAttachmentRevision(
    String room,
    String event,
    String revision,
  ) async {
    requests.add(('original', room, event, revision));
    return pixels;
  }

  @override
  Future<Uint8List> downloadAttachment(String room, String event) =>
      throw UnimplementedError();
  @override
  Future<void> sendAttachment(
    String room,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) => throw UnimplementedError();
}

void main() {
  const photo = Attachment(
    name: 'photo.png',
    mime: 'image/png',
    size: 70,
    image: true,
    encrypted: true,
    contentRevision: 'reply:image-revision',
  );
  const original = r'$original', room = '!images:test';
  const quote = ReplyPreview(
    eventId: original,
    senderName: 'Alex',
    senderId: '@alex:test',
    body: 'Photo caption',
    unavailable: false,
    image: photo,
  );
  const removed = ReplyPreview(
    eventId: original,
    senderName: 'Alex',
    senderId: '@alex:test',
    body: 'Message removed',
    unavailable: false,
  );
  late _Images backend;
  late ChatController controller;
  late int jumps;
  setUp(() {
    backend = _Images();
    controller = ChatController(backend);
    jumps = 0;
  });
  tearDown(() => controller.dispose());

  Future<void> show(
    WidgetTester tester, {
    bool inline = true,
    ReplyPreview reply = quote,
    Future<void> Function()? load,
  }) async {
    await tester.pumpWidget(
      BloatApplication(
        theme: bloatTheme(
          Brightness.dark,
          preferences: AppearancePreferences(showInlineImages: inline),
        ),
        home: CupertinoPageScaffold(
          child: Center(
            child: MessageRow(
              controller: controller,
              roomId: room,
              usernameColumnWidth: 80,
              message: ChatMessage(
                id: 'outgoing',
                eventId: r'$reply',
                senderId: '@other:test',
                senderName: 'Other',
                body: 'My response',
                timestamp: DateTime(2026),
                reply: reply,
              ),
              onJumpToReply: () => jumps++,
              onLoadReply: load,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> decode(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pumpAndSettle();
  }

  for (final inline in [true, false]) {
    testWidgets(
      'open the quoted original without leaving the reply (inline images $inline)',
      (tester) async {
        await show(tester, inline: inline);
        expect(find.text('In reply to Alex'), findsOneWidget);
        expect(find.text('Photo caption'), findsOneWidget);
        if (inline) {
          backend.thumbnail.complete(Uint8List.fromList(backend.pixels));
          await tester.pump();
          await decode(tester);
          final image = find.byWidgetPredicate(
            (w) => w is Image && w.semanticLabel == 'View image: photo.png',
          );
          expect(tester.getSize(image).width, 96);
          expect(backend.requests, [
            ('thumbnail', room, original, photo.contentRevision),
          ]);
          await tester.tap(image);
        } else {
          expect(backend.requests, isEmpty);
          await tester.tap(find.bySemanticsLabel('Open quoted image'));
        }
        await tester.pump();
        await decode(tester);
        expect(
          tester.widget<ImageViewer>(find.byType(ImageViewer)).bytes,
          same(backend.pixels),
        );
        expect(backend.requests.last, (
          'original',
          room,
          original,
          photo.contentRevision,
        ));
        expect(jumps, 0);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Photo caption'));
        expect(jumps, 1);
      },
    );
  }

  testWidgets('a missing thumbnail reuses the verified original when opened', (
    tester,
  ) async {
    backend.thumbnail.complete(null);
    await show(tester);
    await decode(tester);
    final preview = find.byWidgetPredicate(
      (w) => w is Image && w.semanticLabel == 'View image: photo.png',
    );
    await tester.tap(preview);
    await tester.pumpAndSettle();
    expect(
      tester.widget<ImageViewer>(find.byType(ImageViewer)).bytes,
      same(backend.pixels),
    );
    expect(backend.requests, [
      ('thumbnail', room, original, photo.contentRevision),
      ('original', room, original, photo.contentRevision),
    ]);
    expect(jumps, 0);
  });
  testWidgets('a removed quoted image discards an in-flight thumbnail', (
    tester,
  ) async {
    await show(tester);
    await show(tester, reply: removed);
    backend.thumbnail.complete(backend.pixels);
    await decode(tester);
    expect(find.text('Message removed'), findsOneWidget);
    expect(find.bySemanticsLabel('Open quoted image'), findsNothing);
    expect(find.byType(Image), findsNothing);
    expect(backend.requests.length, 1);
  });

  testWidgets(
    'an unavailable quote loads in place and can retry without navigation',
    (tester) async {
      const missing = ReplyPreview(
        eventId: original,
        senderId: '',
        senderName: '',
        body: '',
        unavailable: true,
      );
      var calls = 0;
      Future<void> load() async {
        calls++;
        throw const ChatFailure('Offline');
      }

      await show(tester, reply: missing, load: load);
      await tester.pumpAndSettle();
      await show(tester, reply: missing, load: load);
      expect(calls, 1);
      await tester.tap(find.text('Retry quote'));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(jumps, 0);
      await show(tester, reply: quote, inline: false);
      expect(find.text('Photo caption'), findsOneWidget);
      expect(find.text('Retry quote'), findsNothing);
    },
  );
}
