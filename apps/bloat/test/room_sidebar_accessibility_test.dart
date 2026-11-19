import 'dart:io';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/rooms/room_sidebar.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/multi_account_backend.dart';

Future<void> _loadLocalFonts(WidgetTester tester) async {
  // Use real font metrics on macOS without skipping coverage on other hosts.
  await tester.runAsync(() async {
    final file = File('/System/Library/Fonts/SFNS.ttf');
    if (!file.existsSync()) return;
    for (final family in [
      '.AppleSystemUIFont',
      '.SF UI Text',
      'CupertinoSystemText',
      'CupertinoSystemDisplay',
    ]) {
      await (FontLoader(family)..addFont(
            Future.value(ByteData.sublistView(file.readAsBytesSync())),
          ))
          .load();
    }
  });
}

void main() {
  for (final accountCount in [1, 2]) {
    for (final scale in [1.0, 2.0]) {
      for (final dense in [false, true]) {
        testWidgets(
          '$accountCount account room rows fit at ${scale * 100}% text (all indicators: $dense)',
          (tester) async {
            await _loadLocalFonts(tester);
            tester.view.physicalSize = const Size(760, 560);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.resetPhysicalSize);
            addTearDown(tester.view.resetDevicePixelRatio);
            final controllers = [
              for (var i = 0; i < accountCount; i++)
                ChatController(
                  MultiAccountBackend('@user$i:test')
                    ..joined = [
                      if (dense)
                        const ChatRoom(
                          id: '!shared:test',
                          name: 'Shared conversation',
                          favourite: true,
                          notificationMode: RoomNotificationMode.muted,
                          unreadCount: 9999,
                          mentionCount: 999,
                          markedUnread: true,
                        )
                      else
                        sharedRoom,
                      sharedSpace,
                    ],
                )..start(),
            ];
            final navigation = AccountNavigation(grouped: false)
              ..updateAccounts([
                for (var i = 0; i < controllers.length; i++)
                  AccountView(
                    id: '$i',
                    userId: controllers[i].backend.userId,
                    controller: controllers[i],
                  ),
              ]);
            addTearDown(() async {
              await tester.pumpWidget(const SizedBox());
              navigation.dispose();
              await tester.runAsync(
                () => Future.wait(controllers.map((value) => value.dispose())),
              );
            });
            await tester.pumpWidget(
              BloatApplication(
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(scale)),
                  child: child!,
                ),
                home: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: dense ? 220 : 280,
                    child: RoomSidebar(
                      controller: controllers.first,
                      navigation: navigation,
                      onSwitchRoom: () {},
                      onToggleTheme: () {},
                      onSignOut: () {},
                    ),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);

            for (var i = 0; i < controllers.length; i++) {
              final row = find.byKey(
                accountCount > 1
                    ? ValueKey((accountId: '$i', roomId: sharedRoom.id))
                    : ValueKey('room-${sharedRoom.id}'),
              );
              expect(row, findsOneWidget);
              final bounds = tester.getRect(row);
              if (scale == 1 && !dense) {
                expect(bounds.height, accountCount > 1 ? 47 : 33);
              }
              final title = find.descendant(
                of: row,
                matching: find.text(sharedRoom.name),
              );
              final label = find.descendant(
                of: row,
                matching: find.text(controllers[i].backend.userId),
              );
              if (dense) {
                expect(tester.getRect(title).width, greaterThanOrEqualTo(120));
                for (final badge in ['999+', '@99+']) {
                  final counter = find.descendant(
                    of: row,
                    matching: find.text(badge),
                  );
                  expect(counter.hitTestable(), findsOneWidget);
                  final counterBounds = tester.getRect(counter);
                  expect(counterBounds.left, greaterThanOrEqualTo(bounds.left));
                  expect(counterBounds.right, lessThanOrEqualTo(bounds.right));
                  expect(
                    counterBounds.bottom,
                    lessThanOrEqualTo(bounds.bottom),
                  );
                }
              }
              expect(label, accountCount > 1 ? findsOneWidget : findsNothing);
              for (final text in [title, if (accountCount > 1) label]) {
                final textBounds = tester.getRect(text);
                expect(textBounds.top, greaterThanOrEqualTo(bounds.top + 4));
                expect(textBounds.bottom, lessThanOrEqualTo(bounds.bottom - 4));
                expect(textBounds.left, greaterThanOrEqualTo(bounds.left));
                expect(textBounds.right, lessThanOrEqualTo(bounds.right));
              }
              expect(row.hitTestable(), findsOneWidget);
              await tester.tap(row);
              await tester.pumpAndSettle();
              expect(navigation.activeAccountId, '$i');
              expect(controllers[i].selection.value?.id, sharedRoom.id);
              expect(tester.takeException(), isNull);
            }
          },
          variant: TargetPlatformVariant.only(TargetPlatform.windows),
        );
      }
    }
  }
}
