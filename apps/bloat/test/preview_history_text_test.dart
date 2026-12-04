import 'package:bloat/core/preview_backend.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a workload can replace the generated history text', () async {
    final preview = PreviewBackend(
      historyText: (index) => index.isOdd
          ? (body: 'plain $index', formattedBody: '<b>bold $index</b>')
          : null,
    );
    addTearDown(preview.shutdown);
    final room = (await preview.watchRooms().first).rooms.first.id;
    final messages = {
      for (final message
          in (await preview.watchTimeline(room, 1).first).messages)
        message.id: message,
    };

    expect(messages['$room-1']!.body, 'plain 1');
    expect(messages['$room-1']!.formattedBody, '<b>bold 1</b>');
    expect(messages['$room-2']!.body, isNot(startsWith('plain')));
    expect(messages['$room-2']!.formattedBody, isNull);
  });
}
