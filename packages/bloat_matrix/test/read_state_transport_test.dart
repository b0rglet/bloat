// Room operations through the real ABI and an owned loopback homeserver fixture.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';
import 'package:test/test.dart';

import 'store_fixture.dart';

const _room = '!read:localhost';
const _user = '@fixture:localhost';
const _event = r'$read-event';
const _avatarUri = 'mxc://localhost/room-picture';
final _thumbnail = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
);

enum _Operation { room, thread, unread }

class _Fixture {
  _Fixture(this.server, this.directory);
  final HttpServer server;
  final Directory directory;
  late final ChatSession session;
  late final RoomSummary room;
  final stopped = Completer<void>();
  final sentSticker = Completer<Map<String, dynamic>>();
  final writes = <({String path, Map<String, dynamic> body})>[];
  int status = HttpStatus.forbidden;
  String code = 'M_FORBIDDEN';
  int syncs = 0;

  static Future<_Fixture> open() async {
    final fixture = _Fixture(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      await Directory.systemTemp.createTemp('bloat-read-errors-'),
    );
    fixture.server.listen((request) => unawaited(fixture.respond(request)));
    var createdSession = false;
    try {
      fixture.session = await ChatSession.login(
        homeserver: 'http://127.0.0.1:${fixture.server.port}',
        username: 'fixture',
        password: 'synthetic-password',
        dataPath: fixture.directory.path,
        storeSecret: 'synthetic-read-store-secret-at-least-32-bytes',
      ).timeout(const Duration(seconds: 10));
      createdSession = true;
      final update = await fixture.session
          .watchRooms()
          .firstWhere((update) => update.rooms.any((room) => room.id == _room))
          .timeout(const Duration(seconds: 10));
      fixture.room = update.rooms.firstWhere((room) => room.id == _room);
      await fixture.session
          .watchTimeline(roomId: _room, subscriptionId: 1)
          .firstWhere(
            (update) => update.messages.any((item) => item.eventId == _event),
          )
          .timeout(const Duration(seconds: 10));
      await fixture.session.closeTimeline(subscriptionId: 1);
      return fixture;
    } catch (_) {
      if (createdSession) {
        await fixture.close();
      } else {
        fixture.stopped.complete();
        await fixture.server.close(force: true);
        await deleteFixtureStore(fixture.directory);
      }
      rethrow;
    }
  }

  Future<void> respond(HttpRequest request) async {
    try {
      final path = request.uri.path;
      var responseStatus = HttpStatus.notFound;
      Object body = {'errcode': 'M_NOT_FOUND', 'error': 'fixture data absent'};
      if (path.endsWith('/versions')) {
        responseStatus = HttpStatus.ok;
        body = {
          'versions': ['v1.15'],
        };
      } else if (path.endsWith('/login')) {
        await request.drain<void>();
        responseStatus = HttpStatus.ok;
        body = {
          'user_id': _user,
          'device_id': 'FIXTURE',
          'access_token': 'synthetic-read-token',
        };
      } else if (path.endsWith('/sync')) {
        if (syncs++ > 0) await stopped.future;
        responseStatus = HttpStatus.ok;
        body = {
          'next_batch': 's1',
          'rooms': {
            'join': {
              _room: {
                'state': {
                  'events': [
                    {
                      'type': 'im.ponies.room_emotes',
                      'state_key': 'cats',
                      'sender': _user,
                      'event_id': r'$pack',
                      'origin_server_ts': 3,
                      'content': {
                        'images': {
                          'wave': {'url': 'mxc://localhost/cat', 'body': 'Cat'},
                        },
                      },
                    },
                    {
                      'type': 'm.room.avatar',
                      'state_key': '',
                      'sender': _user,
                      'event_id': r'$room-avatar',
                      'origin_server_ts': 4,
                      'content': {'url': _avatarUri},
                    },
                    {
                      'type': 'm.room.create',
                      'state_key': '',
                      'sender': _user,
                      'event_id': r'$create',
                      'origin_server_ts': 1,
                      'content': {'creator': _user, 'room_version': '10'},
                    },
                    {
                      'type': 'm.room.member',
                      'state_key': _user,
                      'sender': _user,
                      'event_id': r'$join',
                      'origin_server_ts': 2,
                      'content': {'membership': 'join'},
                    },
                  ],
                },
                'timeline': {
                  'limited': false,
                  'events': [
                    {
                      'type': 'm.room.message',
                      'sender': '@other:localhost',
                      'event_id': _event,
                      'origin_server_ts': 3,
                      'content': {'msgtype': 'm.text', 'body': 'fixture'},
                    },
                    {
                      'type': 'm.room.message',
                      'sender': '@other:localhost',
                      'event_id': r'$fixture-reply',
                      'origin_server_ts': 4,
                      'content': {
                        'msgtype': 'm.text',
                        'body': 'fixture reply',
                        'm.relates_to': {
                          'rel_type': 'm.thread',
                          'event_id': _event,
                        },
                      },
                    },
                  ],
                },
                'ephemeral': {'events': <Object>[]},
                'account_data': {'events': <Object>[]},
              },
            },
          },
        };
      } else if (path.endsWith('/messages') &&
          request.uri.queryParameters['from'] == 'highlight-start') {
        responseStatus = HttpStatus.ok;
        body = {
          'start': 'highlight-start',
          'end': 'highlight-continued',
          'chunk': [
            for (final threaded in [true, false])
              {
                'type': 'm.room.message',
                'room_id': _room,
                'event_id': threaded ? r'$thread-mention' : r'$room-mention',
                'sender': '@mentioner:localhost',
                'origin_server_ts': threaded ? 8000000001 : 51,
                'content': {
                  'msgtype': 'm.text',
                  'body': 'A mention',
                  'm.mentions': {
                    'user_ids': [_user],
                  },
                  if (threaded)
                    'm.relates_to': {
                      'rel_type': 'm.thread',
                      'event_id': _event,
                    },
                },
              },
          ],
        };
      } else if (path.endsWith('/thumbnail/localhost/room-picture')) {
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add(_thumbnail);
        await request.response.close();
        return;
      } else if (path.endsWith('/keys/upload')) {
        await request.drain<void>();
        responseStatus = HttpStatus.ok;
        body = {
          'one_time_key_counts': {'signed_curve25519': 50},
        };
      } else if (path.endsWith('/keys/query')) {
        await request.drain<void>();
        responseStatus = HttpStatus.ok;
        body = {
          'device_keys': <String, Object>{},
          'failures': <String, Object>{},
        };
      } else if (path.contains('/relations/')) {
        responseStatus = HttpStatus.ok;
        body = {'chunk': <Object>[]};
      } else if (request.method == 'PUT' && path.contains('/send/m.sticker/')) {
        final event = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        if (!sentSticker.isCompleted) sentSticker.complete(event);
        responseStatus = HttpStatus.ok;
        body = {'event_id': r'$sent-sticker'};
      } else if (path.endsWith('/pushers/set') ||
          path.endsWith('/read_markers') ||
          path.contains('/receipt/') ||
          (request.method == 'PUT' &&
              path.endsWith('/account_data/m.marked_unread'))) {
        final input = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        writes.add((path: path, body: input));
        responseStatus = status;
        body = status == HttpStatus.ok
            ? <String, Object>{}
            : {'errcode': code, 'error': 'private-server-detail'};
      }
      request.response
        ..statusCode = responseStatus
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await request.response.close();
    } catch (_) {
      // Cancelling sync and shutting down may close its pending connection.
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> run(_Operation operation) async {
    switch (operation) {
      case _Operation.room:
        await session.advanceReadState(
          roomId: _room,
          seenEventId: _event,
          fullyReadEventId: _event,
        );
      case _Operation.thread:
        await session.markThreadRead(
          roomId: _room,
          rootEventId: r'$root',
          eventId: _event,
          public: false,
        );
      case _Operation.unread:
        await session.setRoomUnread(roomId: _room, unread: true);
    }
  }

  Future<void> close() async {
    stopped.complete();
    var shutDown = false;
    try {
      await session.shutdown().timeout(const Duration(seconds: 5));
      shutDown = true;
      await directory.delete(recursive: true);
    } finally {
      session.dispose();
      await server.close(force: true);
      if (!shutDown) await deleteFixtureStore(directory);
    }
  }
}

Matcher _error(CoreErrorKind kind, bool retryable) => throwsA(
  isA<CoreError>()
      .having((error) => error.kind, 'kind', kind)
      .having((error) => error.retryable, 'retryable', retryable)
      .having(
        (error) => error.message,
        'sanitized message',
        isNot(contains('private-server-detail')),
      ),
);

void main() {
  late _Fixture fixture;
  setUp(() async {
    fixture = await _Fixture.open();
    addTearDown(fixture.close);
  });

  test(
    'historical mentions retain all highlight fields across the native ABI',
    () async {
      final page = await fixture.session.roomHighlights(
        _room,
        cached: false,
        from: 'highlight-start',
      );
      expect(page.next, 'highlight-continued');
      expect(page.events, [
        (
          eventId: r'$thread-mention',
          sender: '@mentioner:localhost',
          timestampMs: 8000000001,
          threadRoot: _event,
        ),
        (
          eventId: r'$room-mention',
          sender: '@mentioner:localhost',
          timestampMs: 51,
          threadRoot: null,
        ),
      ]);
    },
  );

  test(
    'native search includes the root and replies only for the matching thread',
    () async {
      Future<List<String>> hits(String root) async {
        final page = await fixture.session
            .searchCachedMessages('fixture', roomId: _room, threadRoot: root)
            .firstWhere((page) => page.complete)
            .timeout(const Duration(seconds: 10));
        return [for (final result in page.results) result.eventId];
      }

      expect(await hits(_event), [r'$fixture-reply', _event]);
      expect(await hits(r'$another-thread'), isEmpty);
    },
  );

  test(
    'a regular room exposes its current avatar through the native ABI',
    () async {
      final room = fixture.room;
      expect(room.isSpace, isFalse);
      expect(room.avatar, _avatarUri);
      expect(
        await fixture.session.roomThumbnail(room.id, room.avatar!),
        _thumbnail,
      );
      expect(
        await fixture.session.roomThumbnail(room.id, 'mxc://localhost/stale'),
        isNull,
      );
    },
  );

  test('a side timeline sends the selected sticker to its thread through the native ABI', () async {
    final view = await fixture.session.createTimelineView();
    final timeline = StreamIterator(
      view.watchTimeline(
        roomId: _room,
        subscriptionId: 2,
        threadRootId: _event,
      ),
    );
    try {
      expect(
        await timeline.moveNext().timeout(const Duration(seconds: 10)),
        isTrue,
      );
      final pack = (await view.stickerPacks(_room)).packs.single;
      final cat = pack.stickers.single;
      expect(cat.body, 'Cat');
      expect(
        await view.stickerThumbnail(_room, 'mxc://localhost/unlisted'),
        isNull,
      );
      Future<void> send(String url) => view.sendSticker(
        roomId: _room,
        packId: pack.id,
        shortcode: cat.shortcode,
        expectedUrl: url,
        threadRootId: _event,
      );
      await expectLater(
        send('mxc://localhost/dog'),
        _error(CoreErrorKind.invalidInput, false),
      );
      await send(cat.url);
      final event = await fixture.sentSticker.future.timeout(
        const Duration(seconds: 10),
      );
      expect(event['url'], 'mxc://localhost/cat');
      final relation = event['m.relates_to'] as Map<String, dynamic>;
      expect(relation['rel_type'], 'm.thread');
      expect(relation['event_id'], _event);
    } finally {
      await timeline.cancel();
      try {
        await view.shutdown();
      } finally {
        view.dispose();
      }
    }
  });

  test('SDK posts a privacy-preserving pusher, removes it and rejects insecure gateways', () async {
    fixture.status = HttpStatus.ok;
    Future<void> configure(
      String? url, {
      String deviceName = 'Bloat for iOS',
      Map<String, Object?> payload = const {
        'aps': {'alert': 'New message', 'sound': 'default'},
        // The account scope always comes from the session's caller.
        'bloat_account': 'spoofed',
      },
    }) => fixture.session.configureMobilePush(
      appId: 'example.ios',
      pushkey: 'opaque',
      accountScope: 'fixture',
      gateway: url,
      deviceName: deviceName,
      payload: payload,
    );
    for (final insecure in [
      'http://push.example/_matrix/push/v1/notify',
      'http://127.0.0.2/_matrix/push/v1/notify',
      'https://user@push.example/_matrix/push/v1/notify',
      'https://push.example/_matrix/push/v1/notify?key=value',
    ]) {
      await expectLater(
        configure(insecure),
        _error(CoreErrorKind.invalidInput, false),
        reason: insecure,
      );
    }
    for (final name in ['', ' ', 'line\nbreak', 'x' * 65]) {
      await expectLater(
        configure('https://push.example/notify', deviceName: name),
        _error(CoreErrorKind.invalidInput, false),
        reason: name,
      );
    }
    await expectLater(
      configure(
        'https://push.example/notify',
        payload: {'padding': 'x' * 2048},
      ),
      _error(CoreErrorKind.invalidInput, false),
    );
    expect(fixture.writes, isEmpty);
    await configure('https://push.example/_matrix/push/v1/notify');
    final write = fixture.writes.single;
    expect(write.path, endsWith('/pushers/set'));
    expect(write.body['append'], true);
    expect(write.body['pushkey'], 'opaque');
    expect(write.body['app_display_name'], 'Bloat');
    expect(write.body['device_display_name'], 'Bloat for iOS');
    expect(write.body['data'], {
      'url': 'https://push.example/_matrix/push/v1/notify',
      'format': 'event_id_only',
      'default_payload': {
        'bloat_account': 'fixture',
        'aps': {'alert': 'New message', 'sound': 'default'},
      },
    });
    // A gateway on the homeserver's own loopback interface may use HTTP, as
    // local test setups do, and Android pushers carry their own payload.
    await configure(
      'http://127.0.0.1:8080/_matrix/push/v1/notify',
      deviceName: 'Bloat for Android',
      payload: const {},
    );
    expect(
      fixture.writes.last.body['device_display_name'],
      'Bloat for Android',
    );
    expect(fixture.writes.last.body['data'], {
      'url': 'http://127.0.0.1:8080/_matrix/push/v1/notify',
      'format': 'event_id_only',
      'default_payload': {'bloat_account': 'fixture'},
    });
    await configure(null);
    expect(fixture.writes.last.body, {
      'app_id': 'example.ios',
      'pushkey': 'opaque',
      'kind': null,
    });
  });

  for (final operation in _Operation.values) {
    test(
      '${operation.name} permanent rejection crosses ABI and explicit retry works',
      () async {
        await expectLater(
          fixture.run(operation),
          _error(CoreErrorKind.roomUnavailable, false),
        );
        expect(fixture.writes, hasLength(1));
        final request = fixture.writes.single;
        switch (operation) {
          case _Operation.room:
            expect(request.path, endsWith('/read_markers'));
            expect(request.body, {'m.fully_read': _event});
          case _Operation.thread:
            expect(request.path, contains('/receipt/m.read.private/'));
            expect(request.body['thread_id'], r'$root');
          case _Operation.unread:
            expect(request.path, endsWith('/account_data/m.marked_unread'));
            expect(request.body['unread'], isTrue);
        }
        fixture.status = HttpStatus.ok;
        await fixture.run(operation);
        if (operation == _Operation.room) {
          expect(fixture.writes, hasLength(3));
          expect(fixture.writes[1].path, request.path);
          expect(fixture.writes[1].body, request.body);
          final receipt = fixture.writes.last;
          expect(receipt.path, contains('/receipt/m.read.private/'));
          expect(Uri.decodeComponent(receipt.path), endsWith('/$_event'));
          expect(receipt.body, {'thread_id': 'main'});
        } else {
          expect(fixture.writes, hasLength(2));
        }
      },
    );
  }

  test('expired access token crosses ABI as terminal session error', () async {
    fixture
      ..status = HttpStatus.unauthorized
      ..code = 'M_UNKNOWN_TOKEN';
    await expectLater(
      fixture.run(_Operation.room),
      _error(CoreErrorKind.sessionExpired, false),
    );
    expect(fixture.writes, hasLength(1));
  });

  test(
    'transient HTTP status takes precedence over the Matrix error code',
    () async {
      fixture
        ..status = HttpStatus.serviceUnavailable
        // The SDK does not internally retry M_UNRECOGNIZED. Our adapter still
        // preserves the transient status for the application's later retry.
        ..code = 'M_UNRECOGNIZED';
      await expectLater(
        fixture.run(_Operation.unread),
        _error(CoreErrorKind.network, true),
      );
      expect(fixture.writes, hasLength(1));
    },
  );
}
