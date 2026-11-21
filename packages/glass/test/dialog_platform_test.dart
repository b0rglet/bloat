import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

void main() {
  for (final (host, override, height) in const [
    (TargetPlatform.android, TargetPlatform.macOS, 28.0),
    (TargetPlatform.macOS, TargetPlatform.android, 44.0),
    (TargetPlatform.android, null, 44.0),
    (TargetPlatform.macOS, null, 28.0),
  ]) {
    testWidgets(
      'dialog preserves ${override?.name ?? 'default'} controls on ${host.name}',
      (tester) async {
        const openerKey = ValueKey('opener');
        const dialogKey = ValueKey('dialog-action');
        String? result;
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        });
        await tester.pumpWidget(
          CupertinoApp(
            home: GlassTheme(
              data: const GlassThemeData(),
              platform: override,
              child: Center(
                child: Builder(
                  builder: (context) => GlassButton(
                    key: openerKey,
                    onPressed: () async {
                      result = await showGlassDialog<String>(
                        context: context,
                        builder: (context) => GlassButton(
                          key: dialogKey,
                          onPressed: () => Navigator.pop(context, 'chosen'),
                          child: const Text('Choose'),
                        ),
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );
        final opener = find.byKey(openerKey);
        expect(GlassTheme.platformOf(tester.element(opener)), override ?? host);
        expect(tester.getSize(opener).height, height);
        await tester.tap(opener);
        await tester.pumpAndSettle();
        final action = find.byKey(dialogKey);
        expect(GlassTheme.platformOf(tester.element(action)), override ?? host);
        expect(tester.getSize(action).height, height);
        await tester.tap(action);
        await tester.pumpAndSettle();
        expect(result, 'chosen');
        expect(action, findsNothing);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(host),
    );
  }
}
