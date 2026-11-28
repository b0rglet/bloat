import 'package:bloat/app/appearance_panel.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/generic_platform.dart';

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'timestamp controls publish preferences and immediately update the preview',
    (tester) async {
      tester.view.physicalSize = const Size(900, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      AppearancePreferences? saved;
      await tester.pumpWidget(
        BloatApplication(
          home: AppearancePanel(
            preferences: const AppearancePreferences(),
            onChanged: (value) => saved = value,
          ),
        ),
      );
      final preview = find.byKey(const ValueKey('timestamp-preview'));
      expect(tester.widget<Text>(preview).data, 'Preview: 2026-01-31 13:10:45');

      await tester.ensureVisible(find.text('12-hour'));
      await tester.tap(find.text('12-hour'));
      await tester.pumpAndSettle();
      expect(saved!.clockFormat, ClockFormat.twelveHour);
      expect(
        tester.widget<Text>(preview).data,
        'Preview: 2026-01-31 1:10:45 PM',
      );

      await tester.tap(find.text('Show seconds'));
      await tester.pumpAndSettle();
      expect(saved!.showMessageSeconds, isFalse);
      expect(tester.widget<Text>(preview).data, 'Preview: 2026-01-31 1:10 PM');

      await tester.tap(find.text('Show date on every message'));
      await tester.pumpAndSettle();
      expect(saved!.showMessageDates, isFalse);
      expect(tester.widget<Text>(preview).data, 'Preview: 1:10 PM');

      await tester.tap(find.text('24-hour'));
      await tester.pumpAndSettle();
      expect(saved!.clockFormat, ClockFormat.twentyFourHour);
      expect(tester.widget<Text>(preview).data, 'Preview: 13:10');

      await tester.tap(find.text('System'));
      await tester.pumpAndSettle();
      expect(saved!.clockFormat, ClockFormat.system);
      expect(tester.takeException(), isNull);
    },
  );
}
