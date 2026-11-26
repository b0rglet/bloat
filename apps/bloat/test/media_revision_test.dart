import 'dart:async';
import 'dart:convert';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/conversation_tools_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/media/attachment_view.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:bloat/features/threads/thread_sidebar.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'thread_panes_test.dart' show settleController;
import 'workspace_controller_test.dart' show WorkspaceTestBackend;
import 'support/glass_finders.dart';

final png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
);

class RevisionBackend extends WorkspaceTestBackend
    implements MediaBackend, RevisionedMediaBackend {
  final requested = <(String, String)>[];
  final pending = <String, Completer<Uint8List>>{};
  @override
  Future<Uint8List> downloadAttachmentRevision(
    String room,
    String id,
    String revision,
  ) {
    requested.add((id, revision));
    return pending[revision]?.future ?? Future.value(png);
  }

  @override
  Future<Uint8List> downloadAttachment(String room, String id) =>
      throw StateError('Production routing must bind a revision.');
  @override
  Future<void> sendAttachment(
    String room,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) async {}
}

class _ForwardingImages extends RevisionBackend
    implements MessageForwardingBackend {
  final forwarded = <(String, String, String)>[];
  @override
  Future<void> forwardMessage(
    String room,
    String row,
    String destination,
  ) async {
    forwarded.add((room, row, destination));
  }
}

class SaveDesktop extends DesktopServices {
  @override
  bool get filesAvailable => true;

  final saved = <(String, Uint8List)>[];
  @override
  Future<bool> saveAttachment(
    String name,
    Uint8List bytes, {
    int? viewId,
  }) async {
    saved.add((name, bytes));
    return true;
  }
}

class RevisionPaneBackend extends RevisionBackend
    implements ConcurrentTimelineBackend, ThreadBackend {
  final views = <RevisionPaneBackend>[];
  @override
  Future<ChatBackend> createTimelineView() async {
    final view = RevisionPaneBackend();
    views.add(view);
    return view;
  }

  @override
  Stream<TimelineBatch> watchThread(
    String room,
    int sub,
    String root, {
    String? eventId,
  }) => watchTimeline(room, sub);
  @override
  Future<void> sendThreadText(String room, String root, String body) async {}
  @override
  Future<void> markThreadRead(
    String room,
    String root,
    String event,
    bool public,
  ) async {}
}

Attachment attachment(String revision, {String name = 'same.png'}) =>
    Attachment(
      name: name,
      mime: 'image/png',
      size: png.length,
      image: true,
      encrypted: true,
      contentRevision: revision,
    );
ChatMessage row(
  String revision, {
  MessageAuthenticity authenticity = MessageAuthenticity.unknown,
}) => ChatMessage(
  authenticity: authenticity,
  id: 'stable-row',
  eventId: r'$stable-event',
  senderId: '@peer:test',
  senderName: 'Peer',
  body: 'same.png',
  timestamp: DateTime(2026),
  edited: revision != 'a',
  attachment: attachment(revision),
);
Future<void> decoded(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 100)),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('dev.slopbot.desktop_services/events'),
          (_) async => null,
        );
  });
  testWidgets(
    'actual conversation invalidates repeated same-name and same-size image edits',
    (tester) async {
      final backend = _ForwardingImages(), layout = TimelineLayout();
      final chat = ChatController(backend)..start();
      await tester.pump();
      await chat.selectRoom(firstRoom);
      Future<void> publish(int sequence, String revision) async {
        backend.timelines[chat.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: chat.timelineGeneration,
            sequence: sequence,
            messages: [row(revision)],
          ),
        );
        await tester.pump();
        await tester.pump();
      }

      await publish(0, 'a');
      await tester.pumpWidget(
        BloatApplication(
          home: Center(
            child: SizedBox(
              width: 800,
              height: 430,
              child: ValueListenableBuilder<TimelineState>(
                valueListenable: chat.timeline,
                builder: (_, state, _) => ConversationView(
                  controller: chat,
                  state: state,
                  layout: layout,
                  showHeader: false,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final (sequence, revision) in [(0, 'a'), (1, 'b'), (2, 'c')]) {
        if (sequence > 0) {
          final download = backend.pending[revision] = Completer<Uint8List>();
          await publish(sequence, revision);
          expect(find.byType(Image), findsNothing);
          download.complete(png);
        }
        await decoded(tester);
        expect(find.byType(Image), findsOneWidget);
      }
      await tester.tap(find.byType(Image), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(find.text('Copy image'), findsOneWidget);
      expect(find.text('Save image…'), findsOneWidget);
      expect(find.text('Copy text'), findsNothing);
      await tester.tap(find.text('Forward…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('${secondRoom.name} · ${secondRoom.id}'));
      await tester.pump();
      await tester.tap(find.text('Forward'));
      await tester.pumpAndSettle();
      expect(backend.forwarded, [(firstRoom.id, 'stable-row', secondRoom.id)]);
      await tester.pumpAndSettle();
      expect(backend.requested, [
        ('stable-row', 'a'),
        ('stable-row', 'b'),
        ('stable-row', 'c'),
      ]);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(chat.dispose);
      layout.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
  testWidgets(
    'in-flight preview is discarded and automatic requests coalesce to latest revision',
    (tester) async {
      final backend = RevisionBackend();
      backend.pending['a'] = Completer<Uint8List>();
      backend.pending['c'] = Completer<Uint8List>();
      Future<void> show(String revision, bool auto) => tester.pumpWidget(
        BloatApplication(
          home: AttachmentView(
            attachment: attachment(revision),
            status: SendStatus.sent,
            autoPreview: auto,
            load: () => backend.downloadAttachmentRevision(
              firstRoom.id,
              'row',
              revision,
            ),
          ),
        ),
      );
      await show('a', true);
      await show('b', true);
      await show('c', false);
      await show('c', true);
      expect(backend.requested, [('row', 'a')]);
      backend.pending['a']!.complete(Uint8List(1));
      await tester.pump();
      expect(backend.requested, [('row', 'a'), ('row', 'c')]);
      expect(find.byType(Image), findsNothing);
      expect(find.textContaining('Could not load'), findsNothing);
      backend.pending['c']!.complete(png);
      await decoded(tester);
      expect(find.byType(Image), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'borrowed thread root refreshes media revision and visible authenticity without replacing action owner',
    (tester) async {
      final backend = RevisionPaneBackend();
      final main = ChatController(backend)..start();
      final layout = TimelineLayout();
      await main.selectRoom(firstRoom);
      Future<void> publish(
        int sequence,
        String revision,
        MessageAuthenticity authenticity,
      ) async {
        backend.timelines[main.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: main.timelineGeneration,
            sequence: sequence,
            messages: [row(revision, authenticity: authenticity)],
          ),
        );
        await tester.pump();
        await tester.pumpAndSettle();
      }

      await publish(0, 'a', MessageAuthenticity.verified);
      await settleController(
        tester,
        main.openThread(firstRoom, r'$stable-event'),
      );
      final pane = main.threadPanel.value!;
      backend.views.single.timelines[pane.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: pane.timelineGeneration,
          sequence: 0,
          messages: [
            ChatMessage(
              id: 'reply-row',
              eventId: r'$reply',
              threadRootId: r'$stable-event',
              senderId: '@peer:test',
              senderName: 'Peer',
              body: 'Thread reply',
              timestamp: DateTime(2026),
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pumpWidget(
        BloatApplication(
          home: SizedBox(
            width: 500,
            height: 650,
            child: ThreadSidebar(controller: main, layout: layout),
          ),
        ),
      );
      await tester.pumpAndSettle();
      ChatMessage currentRoot() => pane.timeline.value.messages.firstWhere(
        (m) => m.eventId == r'$stable-event',
      );
      expect(currentRoot().attachment!.contentRevision, 'a');
      await downloadMessageAttachment(
        pane.backendForMessage(currentRoot()) as MediaBackend,
        firstRoom.id,
        currentRoot(),
      );
      await publish(1, 'b', MessageAuthenticity.verified);
      expect(currentRoot().attachment!.contentRevision, 'b');
      expect(
        pane.backendForMessage(pane.timeline.value.messages.first),
        same(backend),
      );
      await downloadMessageAttachment(
        pane.backendForMessage(currentRoot()) as MediaBackend,
        firstRoom.id,
        currentRoot(),
      );
      expect(backend.requested, [('stable-row', 'a'), ('stable-row', 'b')]);
      await publish(2, 'b', MessageAuthenticity.sentInClear);
      expect(
        find.text('Unencrypted message in an encrypted conversation'),
        findsNothing,
      );
      expect(
        findGlassTooltip('Unencrypted message in an encrypted conversation'),
        findsOneWidget,
      );
      expect(currentRoot().authenticity, MessageAuthenticity.sentInClear);
      expect(backend.requested.length, 2);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
      layout.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
  testWidgets(
    'pending save cannot associate old bytes with replacement filename',
    (tester) async {
      final desktop = SaveDesktop(), pending = Completer<Uint8List>();
      Future<void> show(String revision, Future<Uint8List> Function() load) =>
          tester.pumpWidget(
            BloatApplication(
              home: AttachmentView(
                autoPreview: false,
                attachment: attachment(revision, name: '$revision.png'),
                status: SendStatus.sent,
                desktop: desktop,
                load: load,
              ),
            ),
          );
      await show('a', () => pending.future);
      await tester.tap(find.text('Save…'));
      await tester.pump();
      await show('b', () async => png);
      pending.complete(Uint8List.fromList([1, 2, 3]));
      await tester.pumpAndSettle();
      expect(desktop.saved, isEmpty);
      await tester.tap(find.text('Save…'));
      await tester.pumpAndSettle();
      expect(desktop.saved.single.$1, 'b.png');
      expect(desktop.saved.single.$2, png);
      await tester.pumpWidget(const SizedBox());
    },
  );
  test(
    'gallery downloads bind canonical event ID and content revision',
    () async {
      final backend = RevisionBackend();
      await downloadMessageAttachment(
        backend,
        firstRoom.id,
        row('current'),
        eventId: true,
      );
      expect(backend.requested.single, (r'$stable-event', 'current'));
    },
  );
}
