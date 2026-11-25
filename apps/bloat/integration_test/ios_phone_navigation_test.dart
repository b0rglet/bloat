import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'a phone keeps room and thread drafts through sheets, Back and an edge swipe',
    (tester) async {
      await tester.pumpWidget(
        BloatApp(initialBackend: ThreadedPreviewBackend()),
      );
      await tester.pumpAndSettle();
      final tabs = find.byKey(const ValueKey('mobile-tab-Chats'));
      final screen = MediaQueryData.fromView(tester.view);
      expect(
        screen.orientation,
        Orientation.portrait,
        reason: 'Run on a standard iPhone in portrait.',
      );
      expect(
        tester.getBottomLeft(tabs).dy,
        lessThanOrEqualTo(screen.size.height - screen.viewPadding.bottom),
      );
      Future<void> tap(Finder finder) async {
        await tester.tap(finder.hitTestable().first);
        await tester.pumpAndSettle();
      }

      final input = find.descendant(
        of: find.byKey(const ValueKey('composer-glass')),
        matching: find.byType(EditableText),
      );
      String draft() => tester.widget<EditableText>(input).controller.text;
      final rail = find.byKey(const ValueKey('mobile-spaces-column'));
      await tester.dragFrom(
        Offset(1, screen.size.height / 2),
        const Offset(90, 0),
      );
      await tester.pumpAndSettle();
      expect(rail.hitTestable(), findsOneWidget);
      await tap(find.bySemanticsLabel('Creative studio'));
      expect(rail, findsNothing);
      expect(find.text('Photography').hitTestable(), findsOneWidget);
      await tap(find.byKey(const ValueKey('mobile-spaces')));
      await tap(find.bySemanticsLabel('All conversations'));
      await tap(find.text('General'));
      expect(tabs.hitTestable(), findsNothing);
      final back = find.byKey(const ValueKey('back-to-chats'));
      expect(
        tester.getTopLeft(back).dy,
        greaterThanOrEqualTo(screen.viewPadding.top),
      );
      await tester.enterText(input, 'Room draft on iPhone');
      await tap(find.byKey(const ValueKey('mobile-attach')));
      expect(find.text('Photo Library').hitTestable(), findsOneWidget);
      expect(find.text('Browse Files').hitTestable(), findsOneWidget);
      await tap(find.bySemanticsLabel('Cancel'));
      expect(draft(), 'Room draft on iPhone');
      await tap(find.bySemanticsLabel('Threads'));
      await tap(find.textContaining('Saturday photo walk'));
      expect(draft(), isEmpty);
      await tester.enterText(input, 'Thread draft on iPhone');
      await tap(find.bySemanticsLabel('All threads'));
      await tap(find.bySemanticsLabel('Back to room'));
      expect(draft(), 'Room draft on iPhone');
      await tester.dragFrom(
        Offset(1, screen.size.height / 2),
        Offset(screen.size.width * .85, 0),
      );
      await tester.pumpAndSettle();
      expect(tabs.hitTestable(), findsOneWidget);
      expect(rail, findsNothing);
      await tap(find.text('General'));
      expect(draft(), 'Room draft on iPhone');
      await tap(find.bySemanticsLabel('Threads'));
      await tap(find.textContaining('Saturday photo walk'));
      expect(draft(), 'Thread draft on iPhone');
    },
  );
}
