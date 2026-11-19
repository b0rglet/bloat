import 'dart:async';
import 'dart:typed_data';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/media/attachment_view.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Save implements DesktopFileSave {
  int commits = 0, cancels = 0, writes = 0;
  @override
  Future<void> write(Uint8List bytes) async {
    writes++;
  }

  @override
  Future<void> commit() async {
    commits++;
  }

  @override
  Future<void> cancel() async {
    cancels++;
  }
}

class _Desktop extends DesktopServices {
  final destination = _Save();
  @override
  bool get filesAvailable => true;
  @override
  Future<DesktopFileSave?> beginFileSave(String name, {int? viewId}) async =>
      destination;
}

const _attachment = Attachment(
  name: 'Recording.mp4',
  mime: 'video/mp4',
  size: 30 * 1024 * 1024,
  image: false,
  encrypted: true,
  contentRevision: 'original',
);

void main() {
  testWidgets(
    'removing attachment row cancels download before its first chunk',
    (tester) async {
      var cancelled = false;
      final chunks = StreamController<Uint8List>(
        onCancel: () {
          cancelled = true;
        },
      );
      final desktop = _Desktop();
      await tester.pumpWidget(
        BloatApplication(
          home: AttachmentView(
            attachment: _attachment,
            status: SendStatus.sent,
            load: () async => Uint8List(0),
            stream: () => chunks.stream,
            desktop: desktop,
          ),
        ),
      );
      await tester.tap(find.text('Save…'));
      await tester.pump();
      expect(chunks.hasListener, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(cancelled, isTrue);
      expect(desktop.destination.commits, 0);
      expect(desktop.destination.cancels, greaterThan(0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('content replacement cancels the old download before saving', (
    tester,
  ) async {
    var cancelled = false;
    final chunks = StreamController<Uint8List>(
      onCancel: () {
        cancelled = true;
      },
    );
    final desktop = _Desktop();
    Widget view(Attachment attachment) => BloatApplication(
      home: AttachmentView(
        attachment: attachment,
        status: SendStatus.sent,
        load: () async => Uint8List(0),
        stream: () => chunks.stream,
        desktop: desktop,
      ),
    );
    await tester.pumpWidget(view(_attachment));
    await tester.tap(find.text('Save…'));
    await tester.pump();
    await tester.pumpWidget(
      view(
        const Attachment(
          name: 'Edited.mp4',
          mime: 'video/mp4',
          size: 10,
          image: false,
          encrypted: true,
          contentRevision: 'edited',
        ),
      ),
    );
    await tester.pump();
    expect(cancelled, isTrue);
    expect(desktop.destination.commits, 0);
    expect(desktop.destination.cancels, greaterThan(0));
    expect(tester.takeException(), isNull);
  });
}
