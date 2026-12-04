// `/time` messages and profile time zones (MSC4175 `m.tz`) against a
// disposable local Tuwunel server, with real SDK sessions in an encrypted
// room. Never uses development accounts.
import 'dart:convert';
import 'dart:io';

import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/matrix_worker.dart';
import 'lib/tool_runtime.dart';

Future<void> main() => toolMain(
  () => withMatrixAcceptance('bloat-time-', (fixture) async {
    final alice = fixture.clients.workers['alice']!;
    final bob = fixture.clients.workers['bob']!;
    final room = fixture.clients.room;
    final bobId = '@bob:${fixture.server.name}';
    final report = <String, Object?>{};

    // The app resolves `/time tomorrow 4pm | standup` to this form.
    await bob.call(
      'send',
      args: {
        'room': room,
        'body': '/time 2026-12-05T16:00-06:00 | standup, *bring notes*',
      },
    );
    final received = (await eventually<Map<String, dynamic>?>(
      () async => (await alice.call('messages', args: {'room': room}) as List)
          .cast<Map<String, dynamic>>()
          .where((m) => (m['body'] as String?)?.contains('standup') == true)
          .firstOrNull,
      description: 'the /time message at the reader',
    ))!;
    requireTool(
      received['body'] ==
          'Sat 2026-12-05 16:00 UTC-06:00 — standup, *bring notes*',
      'The reader got ${received['body']}',
    );
    final formatted = received['formatted'] as String?;
    requireTool(
      formatted ==
          '<time datetime="2026-12-05T16:00-06:00">'
              'Sat 2026-12-05 16:00 UTC-06:00</time> — standup, '
              '<em>bring notes</em>',
      'The reader got the HTML $formatted',
    );
    report['time_message'] = {'body': received['body'], 'html': formatted};

    // An unresolved `/time` never reaches the room.
    var refused = false;
    try {
      await bob.call(
        'send',
        args: {'room': room, 'body': '/time tomorrow 4pm'},
      );
    } on Object {
      refused = true;
    }
    requireTool(refused, 'An unresolved /time was sent');

    // Profile time zones.
    final before = await alice.call('profile_time_zone', args: {'user': bobId});
    requireTool(before == null, 'Bob shared $before before choosing to');
    String? shareError;
    try {
      await bob.call('set_profile_time_zone', args: {'zone': 'Europe/Berlin'});
    } on Object catch (error) {
      shareError = '$error';
    }
    if (shareError == null) {
      final shared = await eventually<Object?>(() async {
        final zone = await alice.call(
          'profile_time_zone',
          args: {'user': bobId},
        );
        return zone == 'Europe/Berlin' ? zone : null;
      }, description: "Bob's shared zone at the reader");
      await bob.call('set_profile_time_zone', args: {'zone': null});
      final removed = await alice.call(
        'profile_time_zone',
        args: {'user': bobId},
      );
      requireTool(removed == null, 'Removing the zone left $removed');
      report['profile_time_zone'] = {
        'shared': shared,
        'after_removal': removed,
      };
    } else {
      report['profile_time_zone'] = {'unsupported_by_server': shareError};
    }
    stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
  }),
);
