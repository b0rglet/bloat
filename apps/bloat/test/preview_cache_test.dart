import 'dart:async';
import 'dart:convert';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/account/maintenance_panel.dart';
import 'package:bloat/features/media/attachment_view.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'maintenance_widget_test.dart' show MaintenanceFake;

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
);

Attachment _attachment({String revision = 'r1'}) => Attachment(
  name: 'Picture.png',
  mime: 'image/png',
  size: _png.length,
  image: true,
  encrypted: true,
  contentRevision: revision,
);

Widget _view(
  Future<Uint8List> Function() load, {
  required Object owner,
  Object? account,
  String revision = 'r1',
}) => BloatApplication(
  home: AttachmentView(
    attachment: _attachment(revision: revision),
    status: SendStatus.sent,
    load: load,
    previewCacheKey: PreviewCacheKey(
      owner,
      '!room',
      'row',
      revision,
      account: account,
    ),
  ),
);

Finder _preview() => find.byWidgetPredicate(
  (w) => w is Image && w.semanticLabel == 'View image: Picture.png',
);

void main() {
  Future<void> finishPreview(WidgetTester tester) async {
    for (var i = 0; i < 100 && _preview().evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(_preview(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }

  testWidgets(
    'Clear media evicts only the chosen account, including thread panes',
    (tester) async {
      final backend = MaintenanceFake(), other = MaintenanceFake();
      final thread = Object();
      var loads = 0;
      Future<void> showRow(Object owner, {Object? account}) async {
        await tester.pumpWidget(
          _view(
            () async {
              loads++;
              return _png;
            },
            owner: owner,
            account: account,
          ),
        );
        await finishPreview(tester);
      }

      await showRow(backend);
      await showRow(thread, account: backend);
      await showRow(other);
      expect(loads, 3);
      await tester.pumpWidget(
        BloatApplication(home: StoragePanel(backend: backend)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear downloaded media…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear media'));
      await tester.pumpAndSettle();
      expect(backend.clears, 1);
      await tester.pumpWidget(const SizedBox.shrink());

      await showRow(other);
      expect(loads, 3);
      await showRow(backend);
      await showRow(thread, account: backend);
      expect(loads, 5);
    },
  );

  testWidgets('a download in flight during Clear cannot refill the cache', (
    tester,
  ) async {
    final owner = Object();
    final download = Completer<Uint8List>();
    var loads = 0;
    Future<Uint8List> load() {
      loads++;
      return download.future;
    }

    await tester.pumpWidget(_view(load, owner: owner));
    expect(loads, 1);
    clearAttachmentPreviews(owner);
    download.complete(_png);
    await finishPreview(tester);
    await tester.pumpWidget(_view(load, owner: owner));
    expect(loads, 2);
    await finishPreview(tester);
  });

  testWidgets('a rebuilt row shows its preview without loading it again', (
    tester,
  ) async {
    final owner = Object();
    var loads = 0;
    Future<Uint8List> load() async {
      loads++;
      return _png;
    }

    await tester.pumpWidget(_view(load, owner: owner));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pumpAndSettle();
    expect(_preview(), findsOneWidget);
    expect(loads, 1);

    // Leaving the conversation drops the row; returning builds a new one.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(_view(load, owner: owner));
    expect(_preview(), findsOneWidget);
    expect(find.bySemanticsLabel('Loading image preview'), findsNothing);
    expect(loads, 1);

    // A changed attachment, or another account, loads its own bytes.
    await tester.pumpWidget(_view(load, owner: owner, revision: 'r2'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pumpAndSettle();
    expect(loads, 2);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(_view(load, owner: Object()));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pumpAndSettle();
    expect(loads, 3);
  });

  testWidgets('a preview that never arrives ends with Load preview', (
    tester,
  ) async {
    final never = Completer<Uint8List>();
    var loads = 0;
    await tester.pumpWidget(
      _view(() {
        loads++;
        return never.future;
      }, owner: Object()),
    );
    expect(find.bySemanticsLabel('Loading image preview'), findsOneWidget);
    await tester.pump(previewLoadTimeout - const Duration(seconds: 1));
    expect(find.bySemanticsLabel('Loading image preview'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.bySemanticsLabel('Loading image preview'), findsNothing);
    expect(
      find.textContaining('Could not load the attachment.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Load preview'));
    await tester.pump();
    expect(loads, 2);
    expect(find.bySemanticsLabel('Loading image preview'), findsOneWidget);
    await tester.pump(previewLoadTimeout);
  });
}
