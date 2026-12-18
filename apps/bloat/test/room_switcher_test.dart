import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/rooms/room_switcher.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const account = AccountView(id: 'a', userId: '@me:example.org');
  AccountRoomEntry room(String id, String name) =>
      AccountRoomEntry(account, ChatRoom(id: id, name: name));

  Future<List<String>> matches(WidgetTester tester, String query) async {
    await tester.enterText(find.byType(EditableText), query);
    await tester.pump();
    return [
      for (final text in tester.widgetList<Text>(
        find.descendant(of: find.byType(ListView), matching: find.byType(Text)),
      ))
        text.data!,
    ];
  }

  testWidgets('the keyboard highlight follows a room through live reordering', (
    tester,
  ) async {
    final rooms = List.generate(80, (i) => room('!room$i:test', 'Room $i'));
    Future<void> show(List<AccountRoomEntry> entries) async {
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: RoomSwitcher(rooms: entries, showAccounts: true),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    void expectSelected(AccountRoomEntry entry) {
      final row = find.byKey(ValueKey(entry.ref));
      expect(row.hitTestable(), findsOneWidget);
      expect(tester.widget<Semantics>(row).properties.selected, isTrue);
    }

    await show(rooms);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expectSelected(rooms[1]);
    await show(rooms.reversed.toList());
    expectSelected(rooms[1]);
    // Removing the selected account/room falls back to the first match.
    // Its later return must not resurrect an old selection.
    await show(rooms.reversed.where((entry) => entry != rooms[1]).toList());
    expectSelected(rooms.last);
    await show(rooms.reversed.toList());
    expectSelected(rooms.last);
  });

  testWidgets('page keys move by visible results and respect text input', (
    tester,
  ) async {
    final rooms = List.generate(80, (i) => room('!room$i:test', 'Room $i'));
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: RoomSwitcher(rooms: rooms, showAccounts: false),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final list = find.byType(ListView);
    final page =
        (tester.getSize(list).height /
                tester.widget<ListView>(list).itemExtent!)
            .floor();
    expect(page, greaterThan(1));
    void expectSelected(int index) {
      final row = find.byKey(ValueKey(rooms[index].ref));
      expect(row.hitTestable(), findsOneWidget);
      expect(tester.widget<Semantics>(row).properties.selected, isTrue);
    }

    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.pumpAndSettle();
    expectSelected(page);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.pumpAndSettle();
    expectSelected(2 * page);
    addTearDown(tester.view.resetPhysicalSize);
    tester.view.physicalSize = Size(800, 320) * tester.view.devicePixelRatio;
    await tester.pumpAndSettle();
    expectSelected(2 * page);
    tester.view.resetPhysicalSize();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
    await tester.pumpAndSettle();
    expectSelected(page);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expectSelected(page);

    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'Room',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange(start: 0, end: 4),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.pump();
    expectSelected(0);
  });

  testWidgets('names rank before room IDs and short queries skip IDs', (
    tester,
  ) async {
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: RoomSwitcher(
            showAccounts: false,
            rooms: [
              room('!x9abcdQ:example.org', 'Zulu'),
              room('!qqqqqq:example.org', 'Team abcd'),
              room('!abzzzz:example.org', 'Yankee'),
            ],
          ),
        ),
      ),
    );
    // The named match comes first, then the room whose ID contains the query.
    expect(await matches(tester, 'abcd'), ['Team abcd', 'Zulu']);
    // Two letters match names only: random IDs would match by chance.
    expect(await matches(tester, 'ab'), ['Team abcd']);
    // A full room ID prefix still finds its room.
    expect(await matches(tester, '!abzz'), ['Yankee']);
  });
}
