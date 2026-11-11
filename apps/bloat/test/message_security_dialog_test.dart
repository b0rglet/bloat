import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/account/user_verification.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart' show GlassSurface, GlassTheme;

import 'user_verification_test.dart' show UserVerificationFixture;

const _warning = MessageAuthenticity.authenticityNotGuaranteed;
const _sender = '@alice:example.test';
const _local = '@local:example.test';
const _longSender =
    '@alice.with_a_very_long_matrix_identifier_and_many_distinct_characters_for_wrapping:department.homeserver.example.test';
const _longLocal =
    '@local.account_with_a_very_long_matrix_identifier_that_must_remain_complete:another.department.homeserver.example.test';

class _Routes extends NavigatorObserver {
  var pushes = 0, pops = 0;
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => pushes++;
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => pops++;
}

Future<void> _loadLocalFonts(WidgetTester tester) async {
  await tester.runAsync(() async {
    for (final entry in {
      '.AppleSystemUIFont': '/System/Library/Fonts/SFNS.ttf',
      '.SF UI Text': '/System/Library/Fonts/SFNS.ttf',
      'CupertinoSystemText': '/System/Library/Fonts/SFNS.ttf',
      'CupertinoSystemDisplay': '/System/Library/Fonts/SFNS.ttf',
      'Apple Color Emoji': '/System/Library/Fonts/Apple Color Emoji.ttc',
      'monospace': '/System/Library/Fonts/Menlo.ttc',
    }.entries) {
      final file = File(entry.value);
      if (!file.existsSync()) continue;
      await (FontLoader(entry.key)..addFont(
            Future.value(ByteData.sublistView(file.readAsBytesSync())),
          ))
          .load();
    }
    await (FontLoader('packages/cupertino_icons/CupertinoIcons')..addFont(
          rootBundle.load('packages/cupertino_icons/assets/CupertinoIcons.ttf'),
        ))
        .load();
  });
}

Map<String, double> _rect(Rect rect) => {
  'left': rect.left,
  'top': rect.top,
  'width': rect.width,
  'height': rect.height,
};

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String name,
  Map<String, Object?> geometry,
) async {
  const enabled = bool.fromEnvironment('BLOAT_CAPTURE_SECURITY_DIALOG');
  if (!enabled) return;
  const prefix = String.fromEnvironment(
    'BLOAT_SECURITY_CAPTURE_PREFIX',
    defaultValue: 'current',
  );
  if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(prefix)) {
    throw ArgumentError('Capture prefix must be a simple local name.');
  }
  final boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    var root = Directory.current;
    while (!File('${root.path}/AGENTS.md').existsSync()) {
      if (root.parent.path == root.path) {
        throw StateError('Repository root missing');
      }
      root = root.parent;
    }
    final output = Directory(
      '${root.path}/.tools/message-security-dialog-20261111',
    );
    await output.create(recursive: true);
    final image = await boundary.toImage();
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      await File('${output.path}/$prefix-$name.png').writeAsBytes(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
      await File('${output.path}/$prefix-$name.json').writeAsString(
        '${const JsonEncoder.withIndent('  ').convert(geometry)}\n',
      );
    } finally {
      image.dispose();
    }
  });
}

void main() {
  for (final (name, size, scale, brightness, sender, local) in [
    ('normal', const Size(1000, 700), 1.0, Brightness.dark, _sender, _local),
    ('narrow-2x', const Size(480, 420), 2.0, Brightness.dark, _sender, _local),
    (
      'long-ids-2x',
      const Size(480, 420),
      2.0,
      Brightness.dark,
      _longSender,
      _longLocal,
    ),
    ('light', const Size(1000, 700), 1.0, Brightness.light, _sender, _local),
    (
      'light-narrow-2x',
      const Size(480, 420),
      2.0,
      Brightness.light,
      _longSender,
      _longLocal,
    ),
  ]) {
    testWidgets('message security dialog at $name', (tester) async {
      await _loadLocalFonts(tester);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = UserVerificationFixture(local);
      final boundaryKey = GlobalKey();
      final revisions = ValueNotifier(0);
      final routes = _Routes();
      try {
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundaryKey,
            child: ValueListenableBuilder<int>(
              valueListenable: revisions,
              builder: (_, revision, _) => BloatApplication(
                theme: bloatTheme(brightness),
                navigatorObservers: [routes],
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(scale)),
                  child: child!,
                ),
                home: CupertinoPageScaffold(
                  child: Builder(
                    builder: (context) => Center(
                      child: BloatButton(
                        onPressed: () => showMessageSecurityDetails(
                          context,
                          authenticity: _warning,
                          senderId: sender,
                          backend: backend,
                        ),
                        child: const Text('Open message security'),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final initialTransparency = GlassTheme.of(
          tester.element(find.text('Open message security')),
        ).reduceTransparency;
        await tester.tap(find.text('Open message security'));
        await tester.pumpAndSettle();
        final error = tester.takeException();
        final title = find.text('Message security');
        final surface = find
            .ancestor(of: title, matching: find.byType(GlassSurface))
            .first;
        Map<String, Object?> geometry() => {
          'viewport': {'width': size.width, 'height': size.height},
          'text_scale': scale,
          'surface': _rect(tester.getRect(surface)),
          'title': _rect(tester.getRect(title)),
          'sender': _rect(tester.getRect(find.text('Sender: $sender'))),
          'account': _rect(tester.getRect(find.text('Your account: $local'))),
          'explanation': _rect(
            tester.getRect(find.text(messageSecurityExplanation(_warning))),
          ),
          'actions': {
            for (final label in ['Done', 'Account security…', 'Verify user…'])
              label: {
                ..._rect(tester.getRect(find.text(label))),
                'hit_testable':
                    find.text(label).hitTestable().evaluate().length == 1,
              },
          },
          'layout_error': error?.toString(),
        };
        await _capture(tester, boundaryKey, name, geometry());
        expect(error, isNull);
        expect(find.byType(BloatDialog), findsOneWidget);
        expect(routes.pushes, 2);
        expect(GlassTheme.of(tester.element(title)).reduceTransparency, isTrue);
        expect(
          GlassTheme.of(tester.element(find.text('Open message security')))
              .reduceTransparency,
          initialTransparency,
        );
        final bounds = tester.getRect(surface);
        expect(bounds.left, greaterThanOrEqualTo(0));
        expect(bounds.top, greaterThanOrEqualTo(0));
        expect(bounds.right, lessThanOrEqualTo(size.width));
        expect(bounds.bottom, lessThanOrEqualTo(size.height));
        expect(
          tester.getTopLeft(find.text(messageSecurityExplanation(_warning))).dy,
          lessThan(tester.getTopLeft(find.text('Sender: $sender')).dy),
        );
        final scrollbar = find.descendant(
          of: find.byType(BloatDialog),
          matching: find.byType(CupertinoScrollbar),
        );
        expect(scrollbar, findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(BloatDialog),
            matching: find.byWidgetPredicate(
              (widget) => widget is RawScrollbar,
            ),
          ),
          findsOneWidget,
        );
        expect(
          tester.widget<CupertinoScrollbar>(scrollbar).thumbVisibility,
          isTrue,
        );
        expect(backend.requests, isEmpty);
        expect(find.text('Done').hitTestable(), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(BloatDialog),
            matching: find.byType(BackdropFilter),
          ),
          findsNothing,
        );
        final done = tester.getRect(find.text('Done'));
        final initialTitle = tester.getRect(title);
        for (var i = 0; i < 3; i++) {
          revisions.value++;
          await tester.pumpAndSettle();
          expect(tester.getRect(surface), bounds);
          expect(tester.getRect(title), initialTitle);
          expect(tester.getRect(find.text('Done')), done);
          expect(routes.pushes, 2);
        }
        for (final identity in ['Sender: $sender', 'Your account: $local']) {
          final item = find.text(identity);
          expect(
            find.ancestor(of: item, matching: find.byType(BloatSelectionArea)),
            findsOneWidget,
          );
          await tester.ensureVisible(item);
          await tester.pumpAndSettle();
          final viewport = tester.getRect(
            find.descendant(
              of: find.byType(BloatDialog),
              matching: find.byType(SingleChildScrollView),
            ),
          );
          final identityBounds = tester.getRect(item);
          expect(identityBounds.left, greaterThanOrEqualTo(viewport.left));
          expect(identityBounds.right, lessThanOrEqualTo(viewport.right));
          expect(identityBounds.overlaps(viewport), isTrue);
          expect(tester.getRect(find.text('Done')), done);
        }
        for (final label in ['Verify user…', 'Account security…']) {
          await tester.ensureVisible(find.text(label));
          await tester.pumpAndSettle();
          expect(find.text(label).hitTestable(), findsOneWidget);
          expect(tester.getRect(find.text('Done')), done);
        }
        await _capture(tester, boundaryKey, '$name-actions', geometry());
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('Done'));
        await tester.pumpAndSettle();
        expect(find.text('Message security'), findsNothing);
        expect(routes.pops, 1);
        expect(
          GlassTheme.of(tester.element(find.text('Open message security')))
              .reduceTransparency,
          initialTransparency,
        );
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await backend.verification.updates.close();
        backend.accountWarning.dispose();
        revisions.dispose();
      }
    });
  }

  for (final action in ['Account security…', 'Verify user…']) {
    testWidgets('message security replaces its route for $action', (
      tester,
    ) async {
      await _loadLocalFonts(tester);
      tester.view.physicalSize = const Size(1000, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = UserVerificationFixture(_local);
      final routes = _Routes();
      try {
        await tester.pumpWidget(
          BloatApplication(
            navigatorObservers: [routes],
            home: Builder(
              builder: (context) => BloatButton(
                onPressed: () => showMessageSecurityDetails(
                  context,
                  authenticity: _warning,
                  senderId: _sender,
                  backend: backend,
                ),
                child: const Text('Open message security'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open message security'));
        await tester.pumpAndSettle();
        expect(routes.pushes, 2);
        await tester.ensureVisible(find.text(action));
        await tester.tap(find.text(action));
        await tester.pumpAndSettle();
        expect(
          routes.pushes,
          2,
          reason: 'The next step must reuse the explanation route.',
        );
        expect(find.byType(BloatDialog), findsOneWidget);
        expect(find.text('Message security'), findsNothing);
        expect(backend.requests, isEmpty);
        if (action == 'Account security…') {
          expect(find.text('Account settings'), findsOneWidget);
          expect(find.text(_local), findsOneWidget);
          expect(backend.securityLookups, 1);
          await tester.tap(find.text('Done'));
        } else {
          expect(find.text('Your account: $_local'), findsOneWidget);
          expect(find.text('Verify: $_sender'), findsOneWidget);
          await tester.tap(find.text('Cancel'));
        }
        await tester.pumpAndSettle();
        expect(find.byType(BloatDialog), findsNothing);
        expect(routes.pops, 1);
        expect(backend.requests, isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await backend.verification.updates.close();
        backend.accountWarning.dispose();
      }
    });
  }
}
