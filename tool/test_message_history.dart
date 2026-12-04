// Edit histories, kept deleted messages and the server's unredacted content
// (MSC2815) against a disposable local Tuwunel server, with real SDK sessions
// in an encrypted room. Never uses development accounts.
import 'dart:convert';
import 'dart:io';

import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/matrix_worker.dart';
import 'lib/tool_runtime.dart';

Future<void> main() => toolMain(
  () => withMatrixAcceptance('bloat-history-', (fixture) async {
    final alice = fixture.clients.workers['alice']!;
    final bob = fixture.clients.workers['bob']!;
    final room = fixture.clients.room;
    final report = <String, Object?>{};

    Future<Map<String, dynamic>> row(
      Worker worker,
      bool Function(Map<String, dynamic>) test,
      String description,
    ) async => (await eventually<Map<String, dynamic>?>(
      () async => (await worker.call('messages', args: {'room': room}) as List)
          .cast<Map<String, dynamic>>()
          .where(test)
          .firstOrNull,
      description: description,
    ))!;

    Future<Map<String, dynamic>> sent(String body) async {
      await bob.call('send', args: {'room': room, 'body': body});
      return row(
        bob,
        (m) => m['body'] == body && m['event'] != null,
        'the sent message "$body"',
      );
    }

    Future<void> edit(Map<String, dynamic> message, String body) async {
      await bob.call(
        'edit',
        args: {'room': room, 'row': message['id'], 'body': body},
      );
      await row(
        bob,
        (m) =>
            m['event'] == message['event'] &&
            m['body'] == body &&
            m['edit_status'] == null,
        'the edit "$body" sent',
      );
    }

    // Every version of an edited message, from the peer's server relations.
    final draft = await sent('Frist draft');
    await edit(draft, 'First draft');
    await edit(draft, 'Final draft');
    await row(
      alice,
      (m) => m['event'] == draft['event'] && m['body'] == 'Final draft',
      'the final edit at the reader',
    );
    final versions = (await alice.call(
      'edit_history',
      args: {'room': room, 'event': draft['event']},
    ) as List).cast<Map<String, dynamic>>();
    final bodies = [for (final version in versions) version['body']];
    requireTool(
      bodies.join('|') == 'Frist draft|First draft|Final draft',
      'Edit history lists $bodies',
    );
    report['edit_history'] = bodies;

    // A message removed while the reader keeps deleted messages shows its
    // latest edit there, and only there, until the setting is turned off.
    await alice.call('keep_deleted', args: {'keep': true});
    final doomed = await sent('Delete me later');
    await edit(doomed, 'Delete me, edited');
    await row(
      alice,
      (m) => m['event'] == doomed['event'] && m['body'] == 'Delete me, edited',
      'the edited message at the reader',
    );
    await bob.call('redact', args: {'room': room, 'row': doomed['id']});
    final kept = await row(
      alice,
      (m) => m['event'] == doomed['event'] && m['kind'] == 'Redacted',
      'the removal at the reader',
    );
    requireTool(
      kept['deleted_body'] == 'Delete me, edited',
      'The reader kept ${kept['deleted_body']}',
    );
    final senderRow = await row(
      bob,
      (m) => m['event'] == doomed['event'] && m['kind'] == 'Redacted',
      'the removal at the sender',
    );
    requireTool(
      senderRow['deleted_body'] == null,
      'A client that does not keep deleted messages showed one',
    );
    await alice.call('keep_deleted', args: {'keep': false});
    final erased = await row(
      alice,
      (m) => m['event'] == doomed['event'],
      'the removal after erasing',
    );
    requireTool(
      erased['deleted_body'] == null,
      'Turning the setting off left kept text',
    );
    report['kept_deleted_message'] = kept['deleted_body'];

    // MSC2815: the server's copy of removed content, for a moderator.
    final http = HttpClient();
    try {
      Future<(int, Map<String, dynamic>)> request(
        String method,
        String path, {
        String? token,
        Object? body,
      }) async {
        final request = await http.openUrl(
          method,
          Uri.parse('${fixture.server.url}$path'),
        );
        if (token != null) {
          request.headers.set('Authorization', 'Bearer $token');
        }
        if (body != null) {
          request.headers.contentType = ContentType.json;
          request.write(jsonEncode(body));
        }
        final response = await request.close();
        final text = await utf8.decodeStream(response);
        return (
          response.statusCode,
          (text.isEmpty ? <String, dynamic>{} : jsonDecode(text) as Map)
              .cast<String, dynamic>(),
        );
      }

      Future<String> login(String user) async {
        final (status, body) = await request(
          'POST',
          '/_matrix/client/v3/login',
          body: {
            'type': 'm.login.password',
            'identifier': {'type': 'm.id.user', 'user': user},
            'password': fixture.password,
          },
        );
        requireTool(status == 200, 'Could not sign in $user: $status');
        return body['access_token'] as String;
      }

      final moderator = await login('alice'), member = await login('bob');
      final (_, versionsBody) = await request(
        'GET',
        '/_matrix/client/versions',
      );
      final advertised =
          (versionsBody['unstable_features'] as Map?)?['fi.mau.msc2815'];
      const flag = 'fi.mau.msc2815.include_unredacted_content=true';
      String eventPath(
        String roomId,
        String event, {
        bool unredacted = false,
      }) =>
          '/_matrix/client/v3/rooms/${Uri.encodeComponent(roomId)}/event/'
          '${Uri.encodeComponent(event)}${unredacted ? '?$flag' : ''}';

      final encrypted = doomed['event'] as String;
      final (plainStatus, plain) = await request(
        'GET',
        eventPath(room, encrypted),
        token: moderator,
      );
      final (modStatus, modBody) = await request(
        'GET',
        eventPath(room, encrypted, unredacted: true),
        token: moderator,
      );
      final (memberStatus, memberBody) = await request(
        'GET',
        eventPath(room, encrypted, unredacted: true),
        token: member,
      );
      final modContent = (modBody['content'] as Map?) ?? const {};

      // An unencrypted room, where the original text itself comes back.
      final (_, created) = await request(
        'POST',
        '/_matrix/client/v3/createRoom',
        token: moderator,
        body: {'name': 'Unencrypted history', 'preset': 'private_chat'},
      );
      final open = created['room_id'] as String;
      final (_, said) = await request(
        'PUT',
        '/_matrix/client/v3/rooms/${Uri.encodeComponent(open)}/send/m.room.message/t1',
        token: moderator,
        body: {'msgtype': 'm.text', 'body': 'Plain words to remove'},
      );
      final plainEvent = said['event_id'] as String;
      await request(
        'PUT',
        '/_matrix/client/v3/rooms/${Uri.encodeComponent(open)}/redact/'
            '${Uri.encodeComponent(plainEvent)}/t2',
        token: moderator,
        body: {'reason': 'test'},
      );
      final (openStatus, openBody) = await request(
        'GET',
        eventPath(open, plainEvent, unredacted: true),
        token: moderator,
      );

      report['msc2815'] = {
        'advertised': advertised,
        'encrypted_without_flag': {
          'status': plainStatus,
          'content_keys': (plain['content'] as Map? ?? const {}).keys.toList(),
        },
        'encrypted_moderator': {
          'status': modStatus,
          'type': modBody['type'],
          'content_keys': modContent.keys.toList(),
          'has_ciphertext': modContent.containsKey('ciphertext'),
        },
        'encrypted_member': {
          'status': memberStatus,
          'errcode': memberBody['errcode'],
        },
        'unencrypted_moderator': {
          'status': openStatus,
          'body': (openBody['content'] as Map?)?['body'],
        },
      };
    } finally {
      http.close(force: true);
    }
    stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
  }),
);
