import 'dart:async';
import 'dart:convert';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/media/attachment_view.dart';
import 'package:bloat/features/media/image_viewer.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:desktop_services/desktop_services.dart'
    show DesktopErrorCode, DesktopException;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/glass_finders.dart';

const _streamsReason =
    'This destination has additional file streams that could not be kept, '
    'so it was not replaced. Choose another filename.';
const _markReason =
    'The file could not be marked as downloaded from the Internet, '
    'so it was not saved. Choose another folder.';

class _Desktop extends DesktopServices {
  bool fileAccessAvailable = true;
  final saves = <(String, int?)>[];
  Future<bool> Function() save = () async => true;
  final destination = _Save();
  @override
  bool get filesAvailable => fileAccessAvailable;
  @override
  Future<bool> saveAttachment(String name, Uint8List bytes, {int? viewId}) {
    saves.add((name, viewId));
    return save();
  }

  @override
  Future<DesktopFileSave?> beginFileSave(String name, {int? viewId}) async =>
      destination;
}

class _Save implements DesktopFileSave {
  Object? writeError, commitError, cancelError;
  int writes = 0, commits = 0, cancels = 0;
  @override
  Future<void> write(Uint8List bytes) async {
    writes++;
    if (writeError case final error?) throw error;
  }

  @override
  Future<void> commit() async {
    commits++;
    if (commitError case final error?) throw error;
  }

  @override
  Future<void> cancel() async {
    cancels++;
    if (cancelError case final error?) throw error;
  }
}

const _file = Attachment(
  name: 'Recording.mp4',
  mime: 'video/mp4',
  size: 100,
  image: false,
  encrypted: true,
);

void main() {
  testWidgets(
    'attachment save reports write errors and cancellation accurately',
    (tester) async {
      final desktop = _Desktop();
      desktop.save = () async => throw PlatformException(code: 'writeFailed');
      await tester.pumpWidget(
        BloatApplication(
          home: AttachmentView(
            attachment: _file,
            status: SendStatus.sent,
            desktop: desktop,
            load: () async => Uint8List(100),
          ),
        ),
      );
      await tester.tap(find.text('Save…'));
      await tester.pumpAndSettle();
      // A failure without a reason keeps the safe generic text.
      expect(
        find.text('Could not save the attachment. Try again.'),
        findsOneWidget,
      );
      expect(find.textContaining('Could not load'), findsNothing);
      desktop.save = () async =>
          throw PlatformException(code: 'attachment', message: _streamsReason);
      await tester.tap(find.text('Save…'));
      await tester.pumpAndSettle();
      expect(find.text(_streamsReason), findsOneWidget);
      expect(find.textContaining('Try again'), findsNothing);
      desktop.save = () async => false;
      await tester.tap(find.text('Save…'));
      await tester.pumpAndSettle();
      expect(find.text('Attachment saved.'), findsNothing);
      expect(find.textContaining('Could not save'), findsNothing);
      desktop.save = () async => true;
      await tester.tap(find.text('Save…'));
      await tester.pumpAndSettle();
      expect(find.text('Attachment saved.'), findsOneWidget);
      expect(desktop.saves.last, (
        _file.name,
        defaultTargetPlatform == TargetPlatform.macOS
            ? tester.view.viewId
            : null,
      ));
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets('download failures are distinct from save failures', (
    tester,
  ) async {
    final desktop = _Desktop();
    await tester.pumpWidget(
      BloatApplication(
        home: AttachmentView(
          attachment: _file,
          status: SendStatus.sent,
          desktop: desktop,
          load: () async => throw StateError('offline'),
        ),
      ),
    );
    await tester.tap(find.text('Save…'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Could not load the attachment'),
      findsOneWidget,
    );
    expect(desktop.saves, isEmpty);
    expect(find.textContaining('preview limits'), findsNothing);
  });

  for (final deliveredChunk in [false, true]) {
    testWidgets(
      'stream download failure after chunk=$deliveredChunk survives cleanup failure',
      (tester) async {
        final desktop = _Desktop();
        desktop.destination.cancelError = StateError('cleanup failed');
        Stream<Uint8List> download() async* {
          if (deliveredChunk) yield Uint8List(100);
          throw StateError('offline');
        }

        await tester.pumpWidget(
          BloatApplication(
            home: AttachmentView(
              attachment: _file,
              status: SendStatus.sent,
              desktop: desktop,
              load: () async => throw StateError('legacy load must not run'),
              stream: download,
            ),
          ),
        );
        await tester.tap(find.text('Save…'));
        await tester.pumpAndSettle();
        expect(
          find.text('Could not load the attachment. Try again.'),
          findsOneWidget,
        );
        expect(find.textContaining('Could not save'), findsNothing);
        expect(find.textContaining('preview limits'), findsNothing);
        expect(desktop.destination.writes, deliveredChunk ? 1 : 0);
        expect(desktop.destination.commits, 0);
        expect(desktop.destination.cancels, 1);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final failCommit in [false, true]) {
    testWidgets(
      'stream ${failCommit ? 'commit' : 'write'} failures report save errors',
      (tester) async {
        final desktop = _Desktop();
        if (failCommit) {
          desktop.destination.commitError = StateError('disk full');
        } else {
          desktop.destination.writeError = StateError('disk full');
        }
        await tester.pumpWidget(
          BloatApplication(
            home: AttachmentView(
              attachment: _file,
              status: SendStatus.sent,
              desktop: desktop,
              load: () async => throw StateError('legacy load must not run'),
              stream: () => Stream.value(Uint8List(100)),
            ),
          ),
        );
        await tester.tap(find.text('Save…'));
        await tester.pumpAndSettle();
        expect(
          find.text('Could not save the attachment. Try again.'),
          findsOneWidget,
        );
        expect(find.textContaining('Could not load'), findsNothing);
        expect(find.text('Attachment saved.'), findsNothing);
        expect(desktop.destination.writes, 1);
        expect(desktop.destination.commits, failCommit ? 1 : 0);
        expect(desktop.destination.cancels, 1);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('stream save failures show the platform reason', (tester) async {
    final desktop = _Desktop();
    desktop.destination.commitError = const DesktopException(
      DesktopErrorCode.failed,
      _markReason,
    );
    await tester.pumpWidget(
      BloatApplication(
        home: AttachmentView(
          attachment: _file,
          status: SendStatus.sent,
          desktop: desktop,
          load: () async => throw StateError('legacy load must not run'),
          stream: () => Stream.value(Uint8List(100)),
        ),
      ),
    );
    await tester.tap(find.text('Save…'));
    await tester.pumpAndSettle();
    expect(find.text(_markReason), findsOneWidget);
    expect(find.textContaining('Try again'), findsNothing);
    expect(find.text('Attachment saved.'), findsNothing);
    expect(desktop.destination.commits, 1);
    expect(desktop.destination.cancels, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a save finishing after attachment replacement has no stale feedback',
    (tester) async {
      final desktop = _Desktop(), pending = Completer<bool>();
      desktop.save = () => pending.future;
      Widget view(String name) => BloatApplication(
        home: AttachmentView(
          attachment: Attachment(
            name: name,
            mime: 'application/pdf',
            size: 10,
            image: false,
            encrypted: true,
          ),
          status: SendStatus.sent,
          desktop: desktop,
          load: () async => Uint8List(10),
        ),
      );
      await tester.pumpWidget(view('First.pdf'));
      await tester.tap(find.text('Save…'));
      await tester.pump();
      await tester.pumpWidget(view('Second.pdf'));
      pending.complete(true);
      await tester.pumpAndSettle();
      expect(desktop.saves.single.$1, 'First.pdf');
      expect(find.text('Attachment saved.'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unsupported playback is explained without attempting a download',
    (tester) async {
      var downloads = 0;
      final desktop = _Desktop();
      await tester.pumpWidget(
        BloatApplication(
          home: AttachmentView(
            attachment: _file,
            status: SendStatus.sent,
            desktop: desktop,
            load: () async {
              downloads++;
              return Uint8List(100);
            },
          ),
        ),
      );
      expect(
        find.text(
          'Playback unavailable. Save this file to use another player.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Open player'));
      await tester.pump();
      expect(downloads, 0);
      expect(find.byType(AppKitView), findsNothing);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.linux,
      TargetPlatform.windows,
    }),
  );

  testWidgets(
    'an automatic sidebar thumbnail opens the viewer by clicking it',
    (tester) async {
      final bytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
      );
      await tester.pumpWidget(
        BloatApplication(
          home: Center(
            child: SizedBox(
              width: 300,
              child: AttachmentView.sidebar(
                attachment: Attachment(
                  name: 'Picture.png',
                  mime: 'image/png',
                  size: bytes.length,
                  image: true,
                  encrypted: true,
                ),
                status: SendStatus.sent,
                attribution: 'Alex',
                autoPreview: true,
                desktop: _Desktop()..fileAccessAvailable = false,
                load: () async => bytes,
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pumpAndSettle();
      expect(findGlassTooltip('View image'), findsOneWidget);
      await tester.tap(find.byType(Image));
      await tester.pumpAndSettle();
      expect(find.byType(ImageViewer), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(ImageViewer),
          matching: find.text('Save…'),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );
}
