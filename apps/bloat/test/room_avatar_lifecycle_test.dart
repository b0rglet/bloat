import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/room_features_backend.dart';
import 'package:bloat/core/room_avatar_cache.dart';
import 'package:bloat/features/rooms/room_avatar.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend;

class _Backend extends ControlledBackend implements RoomAvatarBackend {
  final calls = <String>[];
  final replies = <Completer<Uint8List?>>[];

  @override
  Future<Uint8List?> roomThumbnail(String room, String avatar) {
    calls.add(avatar);
    final reply = Completer<Uint8List?>();
    replies.add(reply);
    return reply.future;
  }
}

// A 96 × 48 thumbnail with three vertical bands.
final _picture = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAGAAAAAwCAIAAABhdOiYAAAAuElEQVR4nM3OsQ0AAAyDsPz/dPsEgyVm5N2W1FzCqpHm4UCahwNpHg6keTiQ5uFAmocDaR4OpHk4kObhQJqHA2keDqR5OJDm4UCahwNpHg6keTiQ5uFAmocDaR4OpHk4kObhQJqHA2keDqR5OJDm4UCahwNpHg6keTiQ5uFAmocDaR4OpHk4kObhQJqHA2keDqR5OJDm4UCahwNpHg6keTiQ5uFAmocDaR4OpHk4kObhQJqHA2keDfT+jO8AzwbMPAAAAABJRU5ErkJggg==',
);

Widget _tile(
  ChatController owner,
  String uri, {
  double size = 20,
  String? room,
}) => roomAvatar(
  owner,
  ChatRoom(id: room ?? '!$uri:test', name: 'Room', avatar: uri),
  size: size,
  fallback: const Text('fallback'),
);

Future<void> _show(WidgetTester tester, List<Widget> tiles) =>
    tester.pumpWidget(BloatApplication(home: Wrap(children: tiles)));

void main() {
  test('the account cache evicts the least recently used thumbnail at its byte limit', () async {
    final backend = _Backend(), cache = RoomAvatarCache(backend);
    addTearDown(cache.dispose);
    final bytes = Uint8List(1024 * 1024);
    for (var i = 0; i < 9; i++) {
      final key = (room: '!room-$i:test', avatar: 'image-$i');
      final image = cache.watch(key);
      backend.replies.last.complete(bytes);
      await Future<void>.delayed(Duration.zero);
      expect(image.value, same(bytes));
      cache.unwatch(key);
    }
    const recent = (room: '!room-8:test', avatar: 'image-8');
    expect(cache.watch(recent).value, same(bytes));
    cache.unwatch(recent);
    const oldest = (room: '!room-0:test', avatar: 'image-0');
    expect(cache.watch(oldest).value, isNull);
    expect(backend.calls.length, 10);
    backend.replies.last.complete(null);
    cache.unwatch(oldest);
  });

  testWidgets(
    'rapid scrolling drops unmounted requests and preserves four slots',
    (tester) async {
      final backend = _Backend(), owner = ChatController(backend);
      for (var i = 0; i < 20; i += 4) {
        await _show(tester, [
          for (var j = i; j < i + 4; j++) _tile(owner, 'image-$j'),
        ]);
      }
      await _show(tester, [_tile(owner, 'visible')]);
      expect(backend.calls, ['image-0', 'image-1', 'image-2', 'image-3']);
      backend.replies.first.complete(null);
      await tester.pump();
      expect(backend.calls.last, 'visible');
      for (final reply in backend.replies.skip(1)) {
        reply.complete(null);
      }
      await tester.pump();
      expect(backend.calls.length, 5);
      await _show(tester, []);
      await tester.runAsync(owner.dispose);
    },
  );

  for (final failureBeforeReconnect in [true, false]) {
    testWidgets(
      'sidebar and header share a retry when failure precedes reconnect: $failureBeforeReconnect',
      (tester) async {
        final backend = _Backend(), owner = ChatController(backend);
        owner.connection.value = ConnectionStatus.reconnecting;
        await _show(tester, [
          _tile(owner, 'room'),
          _tile(owner, 'room', size: 28),
        ]);
        if (failureBeforeReconnect) {
          backend.replies.single.complete(null);
          await tester.pump();
        }
        owner.connection.value = ConnectionStatus.online;
        await tester.pump();
        if (!failureBeforeReconnect) {
          expect(backend.calls, ['room']);
          backend.replies.single.completeError(const ChatFailure('Offline'));
          await tester.pump();
        }
        expect(backend.calls, ['room', 'room']);
        backend.replies.last.complete(_picture);
        await tester.pumpAndSettle();
        expect(find.byType(Image), findsNWidgets(2));
        expect(tester.takeException(), isNull);
        await _show(tester, []);
        await tester.runAsync(owner.dispose);
      },
    );
  }

  testWidgets(
    'an unavailable avatar loads when restored and keeps its aspect ratio',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = _Backend(), owner = ChatController(backend);
      for (final uri in ['A', 'B']) {
        await _show(tester, [_tile(owner, uri, room: '!shared:test')]);
        backend.replies.last.complete(null);
        await tester.pump();
      }
      await _show(tester, [_tile(owner, 'A', room: '!shared:test')]);
      expect(backend.calls, ['A', 'B', 'A']);
      backend.replies.last.complete(_picture);
      await tester.pumpAndSettle();
      final image = tester.widget<Image>(find.byType(Image));
      final context = tester.element(find.byType(Image));
      await tester.runAsync(() => precacheImage(image.image, context));
      await tester.pump();
      final decoded = tester.widget<RawImage>(find.byType(RawImage));
      expect(decoded.image!.width, 2 * decoded.image!.height);
      expect(decoded.fit, BoxFit.cover);
      await _show(tester, []);
      await _show(tester, [_tile(owner, 'A', room: '!shared:test')]);
      expect(backend.calls.length, 3);
      await _show(tester, []);
      await tester.runAsync(owner.dispose);
    },
  );

  testWidgets(
    'account disposal releases cached pictures and cancels waiting work',
    (tester) async {
      final backend = _Backend(), owner = ChatController(backend);
      await _show(tester, [_tile(owner, 'cached')]);
      backend.replies.single.complete(_picture);
      await tester.pumpAndSettle();
      await _show(tester, [
        _tile(owner, 'cached'),
        for (var i = 0; i < 5; i++) _tile(owner, 'new-$i'),
      ]);
      expect(find.byType(Image), findsOneWidget);
      expect(backend.calls, ['cached', 'new-0', 'new-1', 'new-2', 'new-3']);
      await tester.runAsync(owner.dispose);
      for (final reply in backend.replies.skip(1)) {
        reply.complete(_picture);
      }
      await tester.pump();
      expect(backend.calls.length, 5);
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsNothing);
      await _show(tester, []);
      final reopened = ChatController(backend);
      await _show(tester, [_tile(reopened, 'cached')]);
      expect(backend.calls.last, 'cached');
      expect(backend.calls.length, 6);
      backend.replies.last.complete(null);
      await _show(tester, []);
      await tester.runAsync(reopened.dispose);
    },
  );
}
