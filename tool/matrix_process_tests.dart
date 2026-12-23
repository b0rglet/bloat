/// Real process-level Matrix tests. Credentials travel only on private pipes.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/matrix_case.dart';
import 'lib/matrix_worker.dart';
import 'lib/reaction_delivery.dart';
import 'matrix_fixture.dart';

void main() {
  matrixTests(coreProcessCases);
}

final coreProcessCases = <String, MatrixTest>{
  'MaintenanceTests.test_cached_search_updates_edits_redactions_and_survives_offline_restart':
      (c) async {
        await c.b('send', {'room': c.room, 'body': 'Search original apricot'});
        final own = await c.waitMessage(c.bob, 'Search original apricot');
        final target = await c.waitMessage(c.alice, 'Search original apricot');
        var result = await eventually(
          () async => (await c.a('search_cache', {
            'query': 'apricot',
            'room': c.room,
          }))['results'],
        );
        expect(result[0]['event'], target['event']);
        await c.b('edit', {
          'room': c.room,
          'row': own['id'],
          'body': 'Search edited pear',
        });
        await c.waitMessage(c.alice, 'Search edited pear');
        await eventually(
          () async =>
              ((await c.a('search_cache', {
                        'query': 'apricot',
                        'room': c.room,
                      }))['results']
                      as List)
                  .isEmpty,
        );
        result = await eventually(
          () async => (await c.a('search_cache', {
            'query': 'pear',
            'room': c.room,
          }))['results'],
        );
        expect(result[0]['event'], target['event']);
        await c.alice.close();
        await c.proxy.setOnline(false);
        final restored = await c.restoreAlice();
        expect(
          (await restored.call(
            'search_cache',
            args: {'query': 'pear', 'room': c.room},
          ))['results'],
          isNotEmpty,
          reason: 'Search must read durable cache without network or a UI timeline.',
        );
        await c.assertNoPlaintext(
          Directory('${c.root.path}/alice'),
          utf8.encode('Search edited pear'),
        );
        await c.proxy.setOnline(true);
        await restored.call('start_sync');
        await eventually(
          () async => (await restored.call('state'))['state'] == 'Online',
        );
        await c.b('redact', {'room': c.room, 'row': own['id']});
        await eventually(
          () async =>
              ((await restored.call(
                        'search_cache',
                        args: {'query': 'pear', 'room': c.room},
                      ))['results']
                      as List)
                  .isEmpty,
        );
      },
  'MaintenanceTests.test_media_cleanup_keeps_encrypted_queue_and_can_refetch_downloads':
      (c) async {
        final payload = List.generate(256 * 1024, (i) => i % 256);
        await c.b('attachment', {
          'room': c.room,
          'name': 'cached.bin',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final attachment = await eventually(
          () async => (await c.rows(c.alice))
              .where((m) => m['attachment'] != null && m['status'] == 'Sent')
              .firstOrNull,
        );
        expect(
          await c.a('download', {'room': c.room, 'row': attachment!['id']}),
          payload,
        );
        final before = await c.a('media_storage');
        await c.a('pause_sends', {'paused': true});
        await c.proxy.setOnline(false);
        await c.a('attachment', {
          'room': c.room,
          'name': 'pending.bin',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final pending = await eventually(() => c.a('queue', {'room': c.room}));
        final after = await c.a('clear_media');
        expect(before['known'] && after['known'], isTrue);
        expect(await c.a('queue', {'room': c.room}), pending);
        await expectLater(
          c.a('download', {'room': c.room, 'row': attachment['id']}),
          throwsA(workerFailure()),
        );
        await c.proxy.setOnline(true);
        await c.a('pause_sends', {'paused': false});
        await eventually(
          () async => (await c.a('queue', {'room': c.room}) as List).isEmpty,
          timeout: const Duration(seconds: 90),
        );
        await eventually(
          () async =>
              (await c.rows(c.bob))
                  .any((m) => m['attachment']?['name'] == 'pending.bin'),
        );
        expect(
          await c.a('download', {'room': c.room, 'row': attachment['id']}),
          payload,
        );
        expect((await c.a('security'))['verified'], isTrue);
      },
  'MaintenanceTests.test_devices_block_current_session_and_revoke_another_with_uiaa':
      (c) async {
        final other = await c.makeWorker();
        final record = await other.call(
          'login',
          args: {
            'server': c.server.url,
            'user': 'alice',
            'password': c.password,
            'path': '${c.root.path}/other-device',
            'secret': fixtureSecret(32),
          },
        );
        final devices = await eventually(() async {
          final value = await c.a('account_devices') as List;
          return value.length >= 2 ? value : null;
        });
        final current = devices!.firstWhere((d) => d['current'] == true);
        expect(current['id'], c.aliceRecord['device']);
        await expectLater(
          c.a('remove_device', {'device': current['id']}),
          throwsA(workerFailure('Use Sign out')),
        );
        final challenge = await c.a('remove_device', {
          'device': record['device'],
        });
        if (challenge['password_required'] == true) {
          await expectLater(
            c.a('remove_device', {
              'device': record['device'],
              'password': 'wrong-fixture-password',
            }),
            throwsA(workerFailure('device-removal authentication')),
          );
          expect(
            (await c.a('remove_device', {
              'device': record['device'],
              'password': c.password,
            }))['password_required'],
            isFalse,
          );
        }
        await eventually(
          () async => (await c.a('account_devices') as List).every(
            (d) => d['id'] != record['device'],
          ),
        );
        expect((await c.a('whoami'))['device'], c.aliceRecord['device']);
        await expectLater(other.call('whoami'), throwsA(workerFailure()));
      },
  'HistoricalNavigationTests.test_dropped_sdk_observers_release_the_polling_task_waker':
      (c) async {
        final result = await c.a('probe_observer_wakers', {'room': c.room});
        expect(result['updates_pending'], isTrue);
        expect(result['receipts_pending'], isTrue);
        expect(
          result['updates_retained'],
          isFalse,
          reason: 'A dropped SDK update observer must release its task waker.',
        );
        expect(
          result['receipts_retained'],
          isFalse,
          reason: 'A dropped SDK receipt observer must release its task waker.',
        );
      },
  'HistoricalNavigationTests.test_reopening_a_room_preserves_loaded_history_and_receives_background_edits':
      (c) async {
        await c.b('send', {
          'room': c.room,
          'body': 'Retained encrypted target',
        });
        final target = await c.waitMessage(c.bob, 'Retained encrypted target');
        await c.bob.call(
          'seed',
          args: {'room': c.room, 'count': 160},
          timeout: const Duration(seconds: 180),
        );
        await c.waitMessage(c.alice, 'Navigation fixture 159');
        final before = await eventually(() async {
          final rows = await c.rows(c.alice);
          if (rows.length >= 160 &&
              rows.any((row) => row['event'] == target['event'])) {
            return rows;
          }
          // A limited sync can deliver the latest event without earlier seed messages.
          await c.a('paginate');
          return null;
        }, description: 'loaded history including the edit target');
        // The seed burst can replace the sender's live window during a
        // limited sync. Resolve a fresh edit handle for the same event
        // without touching the reader's retained timeline.
        await c.b('open', {'room': c.room, 'event': target['event']});
        final editable = await c.waitMessage(
          c.bob,
          'Retained encrypted target',
        );
        expect(editable['event'], target['event']);
        await c.a('close_view', {'room': c.room});
        await c.b('edit', {
          'room': c.room,
          'row': editable['id'],
          'body': 'Updated while another room is open',
        });
        await c.waitMessage(c.bob, 'Updated while another room is open');
        await c.a('open', {'room': c.room});
        expect(
          (await c.rows(c.alice)).length,
          greaterThanOrEqualTo(before!.length),
          reason: 'A warm room must not collapse to the initial SDK page.',
        );
        await c.waitMessage(c.alice, 'Updated while another room is open');
      },
  'HistoricalNavigationTests.test_encrypted_context_beyond_live_window_and_bidirectional_pagination':
      (c) async {
        await c.b('send', {
          'room': c.room,
          'body': 'Old encrypted navigation target',
        });
        final target = (await c.waitMessage(
          c.alice,
          'Old encrypted navigation target',
        ))['event'];
        await c.bob.call(
          'seed',
          args: {'room': c.room, 'count': 620},
          timeout: const Duration(seconds: 180),
        );
        await c.waitMessage(c.alice, 'Navigation fixture 619');
        for (var page = 0; page < 12; page++) {
          final count = (await c.rows(c.alice)).length;
          if (count == 500) break;
          await c.a('paginate');
          await eventually(() async => (await c.rows(c.alice)).length > count);
        }
        await eventually(
          () async => (await c.rows(c.alice)).length == 500,
          timeout: const Duration(seconds: 90),
        );
        expect((await c.rows(c.alice)).length, 500);
        expect(
          (await c.rows(c.alice)).any((m) => m['event'] == target),
          isFalse,
        );
        expect(
          await c.a('resolve_link', {
            'link': 'https://matrix.to/#/${c.room}/$target',
          }),
          {'room': c.room, 'event': target},
        );
        await c.a('open', {'room': c.room, 'event': target});
        final context = await eventually(
          () async => (await c.rows(c.alice))
              .where(
                (m) =>
                    m['event'] == target &&
                    m['body'] == 'Old encrypted navigation target',
              )
              .firstOrNull,
        );
        expect(context!['kind'], 'Text');
        final initial = (await c.rows(c.alice)).length;
        await c.a('newer');
        await eventually(() async => (await c.rows(c.alice)).length > initial);
        await c.a('paginate');
        expect((await c.rows(c.alice)).length, lessThanOrEqualTo(500));
        await c.a('open', {'room': c.room});
        await eventually(() async => (await c.rows(c.alice)).length == 500);
      },
  'ProcessReliabilityTests.test_queued_edit_and_cancellation_survive_sigkill':
      (c) async {
        await c.proxy.setOnline(false);
        await eventually(
          () async => (await c.a('state'))['state'] == 'Reconnecting',
        );
        await c.a('send', {
          'room': c.room,
          'body': 'Queued original for editing',
        });
        final queued = await eventually(
          () async =>
              (await c.rows(c.alice))
                  .where((m) => m['body'] == 'Queued original for editing')
                  .firstOrNull,
        );
        await c.a('edit', {
          'room': c.room,
          'row': queued!['id'],
          'body': 'Edited before the crash',
        });
        final edited = await eventually(
          () async =>
              (await c.rows(c.alice))
                  .where((m) => m['body'] == 'Edited before the crash')
                  .firstOrNull,
        );
        expect(edited!['transaction'], queued['transaction']);
        await c.a('send', {
          'room': c.room,
          'body': 'Cancelled before the crash',
        });
        final cancelled = await eventually(
          () async =>
              (await c.rows(c.alice))
                  .where((m) => m['body'] == 'Cancelled before the crash')
                  .firstOrNull,
        );
        await c.a('cancel', {
          'room': c.room,
          'transaction': cancelled!['transaction'],
        });
        await eventually(
          () async => !(await c.a('queue', {'room': c.room}) as List).contains(
            cancelled['transaction'],
          ),
        );
        await c.alice.kill();
        final restored = await c.restoreAlice();
        expect(
          await restored.call('queue', args: {'room': c.room}),
          isNot(contains(cancelled['transaction'])),
        );
        await restored.call('open', args: {'room': c.room});
        await restored.call('start_sync');
        await c.proxy.setOnline(true);
        await c.waitMessage(c.bob, 'Edited before the crash');
        await c.waitMessage(restored, 'Edited before the crash');
        await restored.call(
          'send',
          args: {'room': c.room, 'body': 'Cancellation delivery barrier'},
        );
        await c.waitMessage(c.bob, 'Cancellation delivery barrier');
        await c.assertOnce(c.bob, 'Edited before the crash');
        expect(
          (await c.rows(c.bob)).any(
            (m) => [
              'Queued original for editing',
              'Cancelled before the crash',
            ].contains(m['body']),
          ),
          isFalse,
        );
      },
  'ProcessReliabilityTests.test_transient_send_failure_recovers_during_healthy_sync':
      (c) async {
        const first = 'Queued during send service outage';
        const second = 'Queued after send service recovery';
        c.proxy.sendServiceUnavailable = true;
        await c.a('send', {'room': c.room, 'body': first});
        await eventually(
          () async => (await c.rows(c.alice))
              .any((row) => row['body'] == first && row['status'] == 'Failed'),
        );
        await c.b('send', {'room': c.room, 'body': 'Sync stayed available'});
        await c.waitMessage(c.alice, 'Sync stayed available');
        expect((await c.a('state'))['state'], 'Online');
        c.proxy.sendServiceUnavailable = false;
        await c.a('send', {'room': c.room, 'body': second});
        await eventually(
          () async =>
              (await c.rows(c.bob))
                  .any((row) => row['body'] == second && row['event'] != null),
          timeout: const Duration(seconds: 90),
          description: 'peer delivery after automatic send queue recovery',
        );
        await c.assertOnce(c.bob, first);
        await c.assertOnce(c.bob, second);
      },
  'ProcessReliabilityTests.test_cancelled_failed_message_restores_healthy_sending':
      (c) async {
        c.proxy.rejectNextMutation = true;
        await c.a('send', {
          'room': c.room,
          'body': 'Rejected message to cancel',
        });
        final failed = await eventually(
          () async => (await c.rows(c.alice))
              .where(
                (row) =>
                    row['body'] == 'Rejected message to cancel' &&
                    row['status'] == 'Failed',
              )
              .firstOrNull,
        );
        await _cancelFailureAndVerifySending(
          c,
          failed!['transaction'] as String,
          'message',
        );
        expect(
          (await c.rows(c.bob))
              .any((row) => row['body'] == 'Rejected message to cancel'),
          isFalse,
        );
      },
  'ProcessReliabilityTests.test_stale_waiting_cancel_cannot_release_later_messages':
      (c) async {
        Future<dynamic> failure() => c.a('failed_room_send', {'room': c.room});
        c.proxy.rejectNextMutation = true;
        await c.a('send', {'room': c.room, 'body': 'First failure'});
        final first = await eventually(failure);
        await c.a('send', {'room': c.room, 'body': 'Originally waiting'});
        await c.a('send', {'room': c.room, 'body': 'Must remain queued'});
        final displayed = await c.a('queue', {'room': c.room}) as List;
        expect(displayed, hasLength(3));
        expect(displayed.first, first['transaction']);
        final waiting = displayed[1] as String;
        final reviewed = await failure();
        expect(reviewed['transaction'], first['transaction']);
        expect(reviewed['waiting'], 2);

        // Another pane resolves A after the final read. The server rejects
        // B, so an old cancellation of waiting B must leave C blocked.
        c.proxy.rejectNextMutation = true;
        await c.recoverFailed(first['transaction'] as String);
        final second = await eventually(failure);
        expect(second['transaction'], waiting);
        expect(
          await c.a('recover_send', {
            'room': c.room,
            'transaction': waiting,
            'action': 'cancel_waiting',
            'review': reviewed['review'],
          }),
          isFalse,
        );
        expect(await failure(), second);
        expect(
          (await c.a('queue', {'room': c.room}) as List),
          displayed.skip(1).toList(),
        );
        expect(
          (await c.rows(c.bob)).any((m) => m['body'] == 'Must remain queued'),
          isFalse,
        );

        // A new explicit discard releases C exactly once.
        await c.recoverFailed(waiting);
        await c.waitMessage(c.bob, 'Must remain queued');
        await c.assertOnce(c.bob, 'Must remain queued');
      },
  'ProcessReliabilityTests.test_recovers_failed_edit_from_another_timeline_after_restart':
      (c) async {
        final root = (await c.waitMessage(
          c.alice,
          'Encrypted baseline',
        ))['event'];
        await c.a('open', {'room': c.room, 'root': root});
        await c.a('thread_send', {
          'room': c.room,
          'root': root,
          'body': 'Reply to edit',
        });
        final target = await c.waitMessage(c.alice, 'Reply to edit');
        c.proxy.rejectNextMutation = true;
        await c.a('edit', {
          'room': c.room,
          'row': target['id'],
          'body': 'Rejected edit',
        });
        final failed = await eventually(
          () => c.a('failed_room_send', {'room': c.room}),
        );
        expect(failed['kind'], 'edit');
        expect(failed['retry'], true);
        await c.a('open', {'room': c.room});
        expect(
          (await c.rows(c.alice)).expand((row) => row['changes'] as List),
          isEmpty,
        );
        await c.a('send', {'room': c.room, 'body': 'After the blocked edit'});
        await eventually(
          () async =>
              (await c.a('queue', {'room': c.room}) as List).length >= 2,
        );
        await c.alice.kill();
        final restored = await c.restoreAlice();
        await restored.call('start_sync');
        await restored.call('open', args: {'room': c.room});
        final review = await restored.call(
          'failed_room_send',
          args: {'room': c.room},
        );
        expect(review['transaction'], failed['transaction']);
        expect(review['kind'], 'edit');
        expect(review['retry'], isTrue);
        expect(review['waiting'], 1);
        expect(review['review'], isNot(failed['review']));
        expect(
          (await c.rows(c.bob))
              .any((row) => row['body'] == 'After the blocked edit'),
          isFalse,
        );
        await c.recoverFailed(
          failed['transaction'] as String,
          sender: restored,
        );
        await c.waitMessage(c.bob, 'After the blocked edit');
        expect(
          await restored.call('failed_room_send', args: {'room': c.room}),
          isNull,
        );
      },
  'ProcessReliabilityTests.test_one_like_even_after_lost_ack_and_stale_sync':
      checkReactionDelivery,
  'ProcessReliabilityTests.test_late_like_survives_focused_history_and_can_be_removed':
      (c) async {
        const peerFirst = 'Encrypted baseline';
        const ownFirst = 'I reacted first';
        final original = await c.waitMessage(c.alice, peerFirst);
        final peer = await c.waitMessage(c.bob, peerFirst);
        Map<String, dynamic> like(Map<String, dynamic> row) => {
          'room': c.room,
          'row': row['id'],
          'key': '👍',
        };
        Future<Map<String, dynamic>> waitForLikes(
          String body,
          int count, {
          required bool selected,
        }) async {
          final match = await eventually(() async {
            final row = await c.waitMessage(c.alice, body);
            final likes = (row['reactions'] as List).singleOrNull;
            return likes != null &&
                    likes['count'] == count &&
                    likes['selected'] == selected &&
                    likes['pending'] == false &&
                    likes['failed'] == false
                ? row
                : null;
          }, description: 'matching live and focused reaction counts');
          return match!;
        }

        await c.b('react', like(peer));
        await waitForLikes(peerFirst, 1, selected: false);
        await c.b('send', {'room': c.room, 'body': ownFirst});
        await c.a('react', like(await c.waitMessage(c.alice, ownFirst)));
        final second = await waitForLikes(ownFirst, 1, selected: true);
        // Either participant's like can fall outside the 30-event context.
        // Let the reader sync between batches to keep the live window.
        for (var i = 0; i < 40; i++) {
          await c.b('send', {'room': c.room, 'body': 'Later message $i'});
          if (i % 8 == 7) await c.waitMessage(c.alice, 'Later message $i');
        }
        await c.b('open', {'room': c.room, 'event': second['event']});
        await c.b('react', like(await c.waitMessage(c.bob, ownFirst)));
        await c.a('react', like(original));
        await waitForLikes(ownFirst, 2, selected: true);
        await waitForLikes(peerFirst, 2, selected: true);
        await c.a('open', {'room': c.room, 'event': original['event']});
        await waitForLikes(ownFirst, 2, selected: true);
        final focused = await waitForLikes(peerFirst, 2, selected: true);
        await c.a('react', like(focused));
        await waitForLikes(peerFirst, 1, selected: false);
        await c.a('open', {'room': c.room});
        await waitForLikes(peerFirst, 1, selected: false);
        await waitForLikes(ownFirst, 2, selected: true);

        // Immediate toggles must not wedge the queue with a duplicate.
        await c.b('open', {'room': c.room});
        final latest = await c.waitMessage(c.alice, 'Later message 39');
        await c.a('react', like(latest));
        await c.a('react', like(latest));
        await c.a('send', {'room': c.room, 'body': 'After quick toggles'});
        await c.waitMessage(c.bob, 'After quick toggles');
        expect(await c.a('failed_room_send', {'room': c.room}), isNull);
      },
  'ProcessReliabilityTests.test_cancelled_failed_reaction_restores_healthy_sending':
      (c) async {
        final target = await c.waitMessage(c.alice, 'Encrypted baseline');
        c.proxy.rejectNextMutation = true;
        await c.a('react', {'room': c.room, 'row': target['id'], 'key': '👍'});
        final failed = await eventually(
          () async => (await c.rows(c.alice))
              .where(
                (row) =>
                    row['event'] == target['event'] &&
                    (row['changes'] as List).any(
                      (change) =>
                          change['kind'] == 'reaction' &&
                          change['failed'] == true,
                    ),
              )
              .firstOrNull,
        );
        final change = (failed!['changes'] as List).firstWhere(
          (change) => change['kind'] == 'reaction',
        );
        await _cancelFailureAndVerifySending(
          c,
          change['transaction'] as String,
          'reaction',
        );
        expect(
          (await c.waitMessage(c.alice, 'Encrypted baseline'))['changes'],
          isEmpty,
        );
      },
  'ProcessReliabilityTests.test_failed_edit_retries_same_transaction_and_failed_removal_can_cancel':
      (c) async {
        final target = await c.waitMessage(c.alice, 'Encrypted baseline');
        await eventually(
          () async => (await c.rows(
            c.alice,
          )).any((m) => m['event'] == target['event'] && m['status'] == 'Sent'),
        );
        c.proxy.rejectNextMutation = true;
        await c.a('edit', {
          'room': c.room,
          'row': target['id'],
          'body': 'Edit retried after rejection',
        });
        var failed = await eventually(
          () async => (await c.rows(c.alice))
              .where(
                (m) =>
                    m['event'] == target['event'] &&
                    m['edit_status'] == 'Failed' &&
                    (m['changes'] as List).isNotEmpty,
              )
              .firstOrNull,
        );
        var change = (failed!['changes'] as List).firstWhere(
          (v) => v['kind'] == 'edit',
        );
        expect(change['failed'], isTrue);
        expect(change['retry'], isTrue);
        await c.recoverFailed(change['transaction'] as String, retry: true);
        await c.waitMessage(c.bob, 'Edit retried after rejection');
        expect(c.proxy.rejectedTransactions, contains(change['transaction']));
        expect(
          c.proxy.sendTransactions
              .where((v) => v == change['transaction'])
              .length,
          1,
        );
        await c.assertOnce(c.bob, 'Edit retried after rejection');
        await eventually(
          () async => (await c.a('queue', {'room': c.room}) as List).isEmpty,
        );
        c.proxy.rejectNextMutation = true;
        await c.a('redact', {'room': c.room, 'row': target['id']});
        failed = await eventually<Map<String, dynamic>?>(
          () async => (await c.rows(c.alice))
              .where(
                (m) =>
                    m['event'] == target['event'] &&
                    m['redaction_status'] == 'Failed' &&
                    (m['changes'] as List).isNotEmpty,
              )
              .firstOrNull,
        );
        change = (failed!['changes'] as List).firstWhere(
          (v) => v['kind'] == 'removal',
        );
        expect(change['failed'], isTrue);
        expect(change['retry'], isFalse);
        await _cancelFailureAndVerifySending(
          c,
          change['transaction'] as String,
          'removal',
        );
        await c.waitMessage(c.alice, 'Edit retried after rejection');
        await eventually(
          () async => (await c.a('queue', {'room': c.room}) as List).isEmpty,
        );
        await c.assertOnce(c.bob, 'Edit retried after rejection');
      },
  'ProcessReliabilityTests.test_offline_queue_survives_sigkill_and_sends_once_after_cold_restore':
      (c) async {
        await c.proxy.setOnline(false);
        await eventually(
          () async => (await c.a('state'))['state'] == 'Reconnecting',
        );
        await c.a('send', {'room': c.room, 'body': 'Queued while offline'});
        final queued = await c.a('queue', {'room': c.room});
        expect(queued.length, 1);
        await c.alice.kill();
        final restored = await c.restoreAlice();
        expect(await restored.call('queue', args: {'room': c.room}), queued);
        await restored.call('open', args: {'room': c.room});
        await restored.call('start_sync');
        await c.proxy.setOnline(true);
        await c.waitMessage(c.bob, 'Queued while offline');
        await c.waitMessage(restored, 'Queued while offline');
        await eventually(
          () async => (await restored.call(
            'queue',
            args: {'room': c.room},
          ) as List).isEmpty,
        );
        await c.assertOnce(c.bob, 'Queued while offline');
        await c.assertOnce(restored, 'Queued while offline');
        await restored.call('paginate');
        await c.waitMessage(restored, 'Encrypted baseline');
      },
  'ProcessReliabilityTests.test_encrypted_media_roundtrip_cache_and_sigkill_queue':
      (c) async {
        final payload = utf8.encode(
          List.filled(32, 'BLOAT PRIVATE ATTACHMENT FIXTURE ').join(),
        );
        await c.proxy.setOnline(false);
        await c.a('attachment', {
          'room': c.room,
          'name': 'Restart file.txt',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final local = await eventually(
          () async => (await c.rows(c.alice))
              .where(
                (m) =>
                    m['body'] == 'Restart file.txt' && m['attachment'] != null,
              )
              .firstOrNull,
        );
        expect(
          await c.a('download', {'room': c.room, 'row': local!['id']}),
          payload,
        );
        await c.alice.kill();
        await c.assertNoPlaintext(
          Directory('${c.root.path}/alice'),
          payload.take(64).toList(),
        );
        final restored = await c.restoreAlice();
        await restored.call('start_sync');
        await restored.call('open', args: {'room': c.room});
        final pending = await eventually(
          () async =>
              (await c.rows(restored))
                  .where((m) => m['body'] == 'Restart file.txt')
                  .firstOrNull,
        );
        expect(
          await restored.call(
            'download',
            args: {'room': c.room, 'row': pending!['id']},
          ),
          payload,
        );
        await c.proxy.setOnline(true);
        final remote = await c.waitMessage(c.bob, 'Restart file.txt');
        await c.waitMessage(restored, 'Restart file.txt');
        expect(remote['attachment']['encrypted'], isTrue);
        expect(remote['attachment']['size'], payload.length);
        expect(
          await c.b('download', {'room': c.room, 'row': remote['id']}),
          payload,
        );
        await c.assertOnce(c.bob, 'Restart file.txt');
        await c.assertNoPlaintext(
          Directory('${c.root.path}/server'),
          payload.take(64).toList(),
          mediaOnly: true,
        );
        await c.assertNoPlaintext(
          Directory('${c.root.path}/bob'),
          payload.take(64).toList(),
        );
      },
  for (final streamed in [false, true])
    'ProcessReliabilityTests.test_${streamed ? 'streamed_' : ''}upload_reports_progress_and_can_cancel_before_media_ack':
        (c) async {
          c.proxy.holdNextUpload = true;
          c.addCleanup(c.proxy.releaseUpload.set);
          await c.a(streamed ? 'attachment_generated_stream' : 'attachment', {
            'room': c.room,
            'name': 'In flight.bin',
            if (streamed) 'size': 256 * 1024,
            if (!streamed) ...{
              'mime': 'application/octet-stream',
              'bytes': List.filled(256 * 1024, 42),
            },
          });
          await c.proxy.acceptedUpload.wait(
            timeout: const Duration(seconds: 30),
          );
          final pending = await eventually(
            () async => (await c.rows(c.alice))
                .where(
                  (m) =>
                      m['body'] == 'In flight.bin' &&
                      m['attachment'] != null &&
                      m['attachment']['total'] > 0,
                )
                .firstOrNull,
          );
          expect(pending!['attachment']['transferred'], greaterThan(0));
          expect(
            pending['attachment']['transferred'],
            lessThanOrEqualTo(pending['attachment']['total']),
          );
          await c.a('cancel', {
            'room': c.room,
            'transaction': pending['transaction'],
          });
          c.proxy.releaseUpload.set();
          await eventually(
            () async =>
                (await c.rows(c.alice))
                    .every((m) => m['body'] != 'In flight.bin'),
          );
          await c.a('send', {
            'room': c.room,
            'body': 'After upload cancellation',
          });
          await c.waitMessage(c.bob, 'After upload cancellation');
          expect(
            (await c.rows(c.bob)).every((m) => m['body'] != 'In flight.bin'),
            isTrue,
          );
        },
  'ProcessReliabilityTests.test_audio_and_video_files_remain_downloadable':
      (c) async {
        final payload = utf8.encode(
          List.filled(16, 'Media type attachment fixture').join(),
        );
        for (final (name, mime) in [
          ('Fixture audio.ogg', 'audio/ogg'),
          ('Fixture video.mp4', 'video/mp4'),
        ]) {
          await c.b('attachment', {
            'room': c.room,
            'name': name,
            'mime': mime,
            'bytes': payload,
          });
          final message = await c.waitMessage(c.alice, name);
          expect(message['attachment']['encrypted'], isTrue);
          expect(message['attachment']['image'], isFalse);
          expect(message['attachment']['size'], payload.length);
          expect(
            await c.a('download', {'room': c.room, 'row': message['id']}),
            payload,
          );
        }
      },
  'ProcessReliabilityTests.test_media_rejects_bad_digest_and_oversize_response_before_cache':
      (c) async {
        final payload = utf8.encode(
          List.filled(16, 'Authenticated encrypted media fixture').join(),
        );
        await c.b('attachment', {
          'room': c.room,
          'name': 'Integrity.txt',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final remote = await c.waitMessage(c.alice, 'Integrity.txt');
        c.proxy.oversizeNextDownload = true;
        await expectLater(
          c.a('download', {'room': c.room, 'row': remote['id']}),
          throwsA(workerFailure()),
        );
        c.proxy.chunkedOversizeNextDownload = true;
        await expectLater(
          c.a('download', {'room': c.room, 'row': remote['id']}),
          throwsA(workerFailure()),
        );
        c.proxy.corruptNextDownload = true;
        await expectLater(
          c.a('download', {'room': c.room, 'row': remote['id']}),
          throwsA(workerFailure()),
        );
        expect(
          await c.a('download', {'room': c.room, 'row': remote['id']}),
          payload,
        );
        await c.proxy.setOnline(false);
        expect(
          await c.a('download', {'room': c.room, 'row': remote['id']}),
          payload,
        );
      },
  'ProcessReliabilityTests.test_media_upload_failure_retry_cancel_and_invalid_input':
      (c) async {
        final payload = utf8.encode(
          List.filled(16, 'Encrypted attachment retry fixture').join(),
        );
        c.proxy.rejectNextUpload = true;
        await c.a('attachment', {
          'room': c.room,
          'name': 'Retry file.txt',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final failed = await eventually(
          () async => (await c.rows(c.alice))
              .where(
                (m) => m['body'] == 'Retry file.txt' && m['status'] == 'Failed',
              )
              .firstOrNull,
        );
        await c.recoverFailed(failed!['transaction'] as String, retry: true);
        final remote = await c.waitMessage(c.bob, 'Retry file.txt');
        expect(
          await c.b('download', {'room': c.room, 'row': remote['id']}),
          payload,
        );
        await c.proxy.setOnline(false);
        await c.a('attachment', {
          'room': c.room,
          'name': 'Cancel file.txt',
          'mime': 'application/octet-stream',
          'bytes': payload,
        });
        final pending = await eventually(
          () async =>
              (await c.rows(c.alice))
                  .where((m) => m['body'] == 'Cancel file.txt')
                  .firstOrNull,
        );
        await c.a('cancel', {
          'room': c.room,
          'transaction': pending!['transaction'],
        });
        await eventually(
          () async =>
              (await c.rows(c.alice))
                  .every((m) => m['body'] != 'Cancel file.txt'),
        );
        await c.proxy.setOnline(true);
        await expectLater(
          c.a('attachment', {
            'room': c.room,
            'name': '../invalid',
            'mime': 'application/octet-stream',
            'bytes': payload,
          }),
          throwsA(workerFailure()),
        );
        await expectLater(
          c.a('attachment', {
            'room': c.room,
            'name': 'Empty.txt',
            'mime': 'text/plain',
            'bytes': <int>[],
          }),
          throwsA(workerFailure()),
        );
      },
  'ProcessReliabilityTests.test_server_commit_then_sigkill_reuses_the_transaction_without_a_duplicate':
      (c) async {
        c.proxy.acceptedSend.clear();
        c.proxy.holdNextSend = true;
        await c.a('send', {
          'room': c.room,
          'body': 'Committed without acknowledgement',
        });
        await c.proxy.acceptedSend.wait(timeout: const Duration(seconds: 30));
        final queued = await c.a('queue', {'room': c.room}) as List;
        expect(queued.length, 1);
        await c.alice.kill();
        c.proxy.releaseSend.set();
        final restored = await c.restoreAlice();
        await restored.call('start_sync');
        await restored.call('open', args: {'room': c.room});
        await c.waitMessage(c.bob, 'Committed without acknowledgement');
        await c.waitMessage(restored, 'Committed without acknowledgement');
        await eventually(
          () async => (await restored.call(
            'queue',
            args: {'room': c.room},
          ) as List).isEmpty,
        );
        await c.assertOnce(c.bob, 'Committed without acknowledgement');
        expect(
          c.proxy.sendTransactions.where((v) => v == queued[0]).length,
          greaterThanOrEqualTo(2),
        );
        await c.assertOnce(restored, 'Committed without acknowledgement');
      },
  'ProcessReliabilityTests.test_suspended_client_and_homeserver_restart_resume_sync':
      (c) async {
        Process.killPid(c.alice.process.pid, ProcessSignal.sigstop);
        try {
          await c.b('send', {
            'room': c.room,
            'body': 'Arrived while the client was suspended',
          });
          await c.waitMessage(c.bob, 'Arrived while the client was suspended');
          await c.proxy.setOnline(false);
          await c.server.stop();
          await c.server.start();
        } finally {
          Process.killPid(c.alice.process.pid, ProcessSignal.sigcont);
        }
        await eventually(
          () async => (await c.a('state'))['state'] == 'Reconnecting',
        );
        await c.proxy.setOnline(true);
        await c.waitMessage(c.alice, 'Arrived while the client was suspended');
        await c.a('send', {
          'room': c.room,
          'body': 'Sent after waking and reconnecting',
        });
        await c.waitMessage(c.bob, 'Sent after waking and reconnecting');
        await c.assertOnce(c.alice, 'Arrived while the client was suspended');
        await c.assertOnce(c.bob, 'Sent after waking and reconnecting');
      },
  'RoomWorkflowTests.test_encrypted_dm_skips_plaintext_reuses_existing_and_exchanges_text':
      (c) async {
        final old = await c.a('create_room', {
          'name': 'Older plaintext direct room',
          'invite': '@bob:bloat.local',
          'direct': true,
          'encrypted': false,
        });
        final result = await c.a('start_dm', {'user': '@bob:bloat.local'});
        final direct = result['room']['id'];
        expect(direct, isNot(old));
        expect(result['room']['encrypted'], isTrue);
        await eventually(
          () async => ((await c.b('state'))['invitations'] as List? ?? []).any(
            (i) => i['id'] == direct,
          ),
        );
        final invite = ((await c.b('state'))['invitations'] as List).firstWhere(
          (i) => i['id'] == direct,
        );
        expect(invite['inviter'], '@alice:bloat.local');
        expect(invite['direct'], isTrue);
        final joined = await c.b('accept_invite', {'room': direct});
        expect(joined['room']['id'], direct);
        expect(joined['room']['encrypted'], isTrue);
        await eventually(
          () async => ((await c.b('state'))['rooms'] as List? ?? []).any(
            (r) => r['id'] == direct,
          ),
        );
        expect(await c.a('parallel_dm', {'user': '@bob:bloat.local'}), [
          direct,
          direct,
        ]);
        expect(
          (await c.b('start_dm', {'user': '@alice:bloat.local'}))['room']['id'],
          direct,
        );
        c.room = direct;
        for (final worker in [c.alice, c.bob]) {
          await worker.call('open', args: {'room': direct});
        }
        await c.a('send', {
          'room': direct,
          'body': 'Encrypted direct message after invitation',
        });
        expect(
          (await c.waitMessage(
            c.bob,
            'Encrypted direct message after invitation',
          ))['kind'],
          'Text',
        );
        await c.b('send', {'room': direct, 'body': 'Encrypted direct reply'});
        await c.waitMessage(c.alice, 'Encrypted direct reply');
        await expectLater(
          c.b('decline_invite', {'room': direct}),
          throwsA(workerFailure('already been accepted')),
        );
        expect(await c.b('cached_rooms'), contains(direct));
      },
  'RoomWorkflowTests.test_declined_invitation_disappears_and_stale_accept_cannot_rejoin':
      (c) async {
        final room = await c.a('create_room', {
          'name': 'Decline this local invitation',
          'invite': '@bob:bloat.local',
        });
        await eventually(
          () async => ((await c.b('state'))['invitations'] as List? ?? []).any(
            (i) => i['id'] == room,
          ),
        );
        await c.b('decline_invite', {'room': room});
        await eventually(
          () async => ((await c.b('state'))['invitations'] as List? ?? [])
              .every((i) => i['id'] != room),
        );
        expect(await c.b('cached_rooms'), isNot(contains(room)));
        await c.b('decline_invite', {'room': room});
        await expectLater(
          c.b('accept_invite', {'room': room}),
          throwsA(workerFailure('no longer available')),
        );
      },
  'RoomWorkflowTests.test_join_links_and_leave_preserve_queued_messages_until_they_send':
      (c) async {
        await c.a('pause_sends', {'paused': true});
        await c.a('send', {
          'room': c.room,
          'body': 'Queued before requesting leave',
        });
        await expectLater(
          c.a('leave_room', {'room': c.room}),
          throwsA(workerFailure('queued messages')),
        );
        expect(await c.a('cached_rooms'), contains(c.room));
        await c.a('pause_sends', {'paused': false});
        await c.waitMessage(c.bob, 'Queued before requesting leave');
        await eventually(
          () async => (await c.a('queue', {'room': c.room}) as List).isEmpty,
        );
        await c.a('leave_room', {'room': c.room});
        await eventually(
          () async => ((await c.a('state'))['rooms'] as List? ?? []).every(
            (r) => r['id'] != c.room,
          ),
        );
        await c.a('leave_room', {'room': c.room});
        final public = await c.b('create_room', {
          'name': 'Local public room',
          'public': true,
          'alias': 'bloat-public',
          'encrypted': false,
        });
        final joined = await c.a('join_room', {
          'target': 'https://matrix.to/#/%23bloat-public%3Abloat.local?via=bloat.local',
        });
        expect(joined['room']['id'], public);
        expect(joined['room']['encrypted'], isFalse);
        expect(
          (await c.a('join_room', {'target': public}))['room']['id'],
          public,
        );
        await c.a('leave_room', {'room': public});
        await expectLater(
          c.a('join_room', {'target': 'https://untrusted.invalid/#/room'}),
          throwsA(workerFailure('room alias')),
        );
        await expectLater(
          c.a('start_dm', {'user': '@alice:bloat.local'}),
          throwsA(workerFailure('another Matrix user')),
        );
      },
};

Future<void> _cancelFailureAndVerifySending(
  MatrixCase c,
  String transaction,
  String kind,
) async {
  expect(c.proxy.rejectedTransactions, contains(transaction));
  expect((await c.a('state'))['state'], 'Online');
  await c.b('send', {'room': c.room, 'body': 'Sync remains healthy for $kind'});
  await c.waitMessage(c.alice, 'Sync remains healthy for $kind');

  // Both an existing queued message and a fresh send must proceed without a
  // reconnect or an explicit retry after the rejected request is cancelled.
  final queued = 'Queued behind rejected $kind';
  await c.a('send', {'room': c.room, 'body': queued});
  await c.recoverFailed(transaction);
  await c.waitMessage(c.bob, queued);
  final fresh = 'Sent after cancelling $kind';
  await c.a('send', {'room': c.room, 'body': fresh});
  await c.waitMessage(c.bob, fresh);
  await c.assertOnce(c.bob, queued);
  await c.assertOnce(c.bob, fresh);
  await eventually(
    () async => (await c.a('queue', {'room': c.room}) as List).isEmpty,
  );
  expect(c.proxy.sendTransactions, isNot(contains(transaction)));
  expect((await c.a('state'))['state'], 'Online');
}
