import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/rooms/room_switcher.dart';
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
