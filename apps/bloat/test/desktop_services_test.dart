import 'dart:async';

import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const desktop = DesktopServices();
  const preferences = MethodChannel('dev.slopbot.bloat/desktop');
  const platform = MethodChannel('dev.slopbot.desktop_services/methods');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() {
    messenger.setMockMethodCallHandler(preferences, null);
    messenger.setMockMethodCallHandler(platform, null);
    debugDefaultTargetPlatformOverride = null;
  });

  for (final platformName in [TargetPlatform.macOS, TargetPlatform.linux]) {
    for (final multiple in [false, true]) {
      test(
        '${platformName.name} quit withdraws only live-client cards (multiple=$multiple)',
        () async {
          debugDefaultTargetPlatformOverride = platformName;
          final configurations = <Map>[];
          messenger.setMockMethodCallHandler(platform, (call) async {
            if (call.method == 'notifications.configure') {
              configurations.add(call.arguments as Map);
              return configurations.length;
            }
            if (call.method == 'notifications.settings') {
              return {'permission': 'authorized'};
            }
            if (call.method == 'window.state') {
              return {'focused': true, 'visible': true};
            }
            return null;
          });
          messenger.setMockMethodCallHandler(preferences, (_) async => null);
          try {
            await desktop.invoke<void>(
              multiple ? 'accounts' : 'account',
              multiple
                  ? {
                      'ids': ['a', 'b'],
                    }
                  : {'id': 'a'},
            );
            if (!multiple) {
              await desktop.savePreferences(
                const NotificationPreferences(enabled: true),
              );
            }
            await desktop.invoke<void>('suspendNotifications', {
              'suspended': true,
            });
            expect(configurations.last['enabled'], isFalse);
            expect(
              configurations.last['clearDelivered'],
              platformName == TargetPlatform.linux,
            );
            await desktop.invoke<void>('suspendNotifications', {
              'suspended': false,
            });
            expect(configurations.last['enabled'], isTrue);
            expect(configurations.last['clearDelivered'], isFalse);
          } finally {
            await desktop.invoke<void>('disposeNative');
          }
        },
      );
    }
  }

  test(
    'Linux missing badges do not fail notifications, actual badge failures do',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      var code = 'unsupported';
      messenger.setMockMethodCallHandler(platform, (call) async {
        if (call.method == 'notifications.badge') {
          throw PlatformException(code: code);
        }
        if (call.method == 'window.state') {
          return {'focused': true, 'visible': true};
        }
        return null;
      });
      expect(desktop.available, isTrue);
      expect(await desktop.windowFocused(), isTrue);
      await desktop.invoke<void>('badge', {'count': 2});
      code = 'failed';
      await expectLater(
        desktop.invoke<void>('badge', {'count': 2}),
        throwsA(
          isA<PlatformException>().having(
            (error) => error.code,
            'code',
            'failed',
          ),
        ),
      );
    },
  );

  test(
    'read focus does not depend on notification preferences or settings',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(preferences, (call) async {
        throw PlatformException(code: 'failed');
      });
      messenger.setMockMethodCallHandler(platform, (call) async {
        calls.add(call.method);
        if (call.method == 'window.state') {
          return {'focused': true, 'visible': true};
        }
        throw PlatformException(code: 'failed');
      });
      expect(await desktop.windowFocused(), isTrue);
      expect(calls, ['window.state']);
    },
  );

  test(
    'account-scoped privacy and revisions survive the platform adapter',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(platform, (call) async {
        calls.add(call);
        if (call.method == 'notifications.configure') return 1;
        if (call.method == 'notifications.configureScope') {
          return (call.arguments as Map)['scope'] == 'a' ? 2 : 3;
        }
        if (call.method == 'notifications.post') return true;
        return null;
      });
      try {
        await desktop.invoke<void>('accounts', {
          'ids': ['a', 'b'],
        });
        for (final id in ['a', 'b']) {
          final prefs = NotificationPreferences(
            enabled: true,
            previews: id == 'a',
          );
          await desktop.invoke<void>('accountPreferences', {
            'account': id,
            'preferences': prefs.toMap(),
            'clearDelivered': false,
          });
          await desktop.invoke<bool>('deliver', {
            'account': id,
            'room': 'shared-room',
            'event': 'shared-event',
            'title': 'Room — @$id:test',
            'body': 'Private text',
            'noisy': true,
            'preferences': prefs.toMap(),
          });
        }
        final posts = calls
            .where((c) => c.method == 'notifications.post')
            .map((c) => c.arguments as Map)
            .toList();
        expect(posts[0]['title'], 'Room — @a:test');
        expect(posts[0]['configuration'], 2);
        expect(posts[1]['title'], 'Bloat');
        expect(posts[1]['body'], 'New message');
        expect(posts[1]['configuration'], 3);
        expect(posts[0]['identifier'], isNot(posts[1]['identifier']));
        await desktop.invoke<void>('clearEvents', {
          'account': 'a',
          'room': 'shared-room',
          'events': ['shared-event'],
        });
        expect((calls.last.arguments as Map)['scope'], 'a');
        await desktop.invoke<void>('clearAccount', {'account': 'a'});
        expect(calls.last.method, 'notifications.clearScope');
        expect(calls.last.arguments, {'scope': 'a'});
      } finally {
        await desktop.invoke<void>('disposeNative');
      }
    },
  );

  test(
    'visible conversations reach native together and can be cleared',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final views = <Map>[];
      messenger.setMockMethodCallHandler(platform, (call) async {
        if (call.method == 'notifications.view') {
          views.add(call.arguments as Map);
        }
        return null;
      });
      await desktop.invoke<void>('view', {
        'targets': ['main', 'thread'],
      });
      await desktop.invoke<void>('view', {'targets': <String>[]});
      expect(views, [
        {
          'targets': ['main', 'thread'],
        },
        {'targets': <String>[]},
      ]);
    },
  );

  test('conversation replacements are stable and opaque while routing keeps room and event', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final posts = <Map>[];
    messenger.setMockMethodCallHandler(platform, (call) async {
      if (call.method == 'notifications.post') {
        posts.add(call.arguments as Map);
        return true;
      }
      return null;
    });
    try {
      await desktop.invoke<bool>('deliver', {
        'account': 'account',
        'room': 'room',
        'event': 'reply',
        'visibilityTarget': r'room/thread/$thread-root',
        'title': 'Title',
        'body': 'Body',
        'noisy': true,
      });
      expect(posts.single['target'], 'room');
      expect(posts.single['marker'], 'reply');
      expect(posts.single['visibilityTarget'], r'room/thread/$thread-root');
      final threadIdentifier = posts.single['identifier'] as String;
      expect(threadIdentifier, isNot(contains(r'$thread-root')));
      expect(threadIdentifier, isNot(contains('account')));
      await desktop.invoke<bool>('deliver', {
        'account': 'account',
        'room': 'room',
        'event': 'newer-reply',
        'visibilityTarget': r'room/thread/$thread-root',
        'title': 'Title',
        'body': 'Body',
        'noisy': true,
      });
      expect(posts.last['identifier'], threadIdentifier);
      await desktop.invoke<bool>('deliver', {
        'account': 'account',
        'room': 'room',
        'event': 'main',
        'title': 'Title',
        'body': 'Body',
        'noisy': true,
      });
      expect(posts.last['target'], 'room');
      expect(posts.last['identifier'], isNot(threadIdentifier));
      await desktop.invoke<bool>('deliver', {
        'account': 'another-account',
        'room': 'room',
        'event': 'other-reply',
        'visibilityTarget': r'room/thread/$thread-root',
        'title': 'Title',
        'body': 'Body',
        'noisy': true,
      });
      expect(posts.last['identifier'], isNot(threadIdentifier));
    } finally {
      await desktop.invoke<void>('disposeNative');
    }
  });

  test(
    'quit suspension disables native posts without persisting preferences',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final saved = const NotificationPreferences(
        enabled: true,
        previews: true,
      ).toMap();
      final configurations = <Map>[];
      var writes = 0, posts = 0;
      messenger.setMockMethodCallHandler(preferences, (call) async {
        if (call.method == 'status') return {'preferences': saved};
        writes++;
        return null;
      });
      messenger.setMockMethodCallHandler(platform, (call) async {
        switch (call.method) {
          case 'notifications.configure':
            configurations.add(call.arguments as Map);
            return configurations.length;
          case 'notifications.settings':
            return {'permission': 'authorized'};
          case 'window.state':
            return {'focused': false, 'visible': true};
          case 'notifications.post':
            posts++;
            return true;
          default:
            return null;
        }
      });
      await desktop.invoke<void>('account', {'id': 'account'});
      await desktop.status();
      await desktop.invoke<void>('suspendNotifications', {'suspended': true});
      expect(configurations.last['enabled'], isFalse);
      expect(configurations.last['badge'], isFalse);
      expect(configurations.last['clearDelivered'], isFalse);
      expect((await desktop.status()).preferences.enabled, isTrue);
      final post = {
        'account': 'account',
        'room': 'room',
        'event': 'event',
        'title': 'Title',
        'body': 'Body',
        'noisy': true,
      };
      expect(await desktop.invoke<bool>('deliver', post), isFalse);
      expect(posts, 0);
      expect(writes, 0);
      expect(configurations.last['enabled'], isFalse);
      await desktop.invoke<void>('suspendNotifications', {'suspended': false});
      expect(configurations.last['enabled'], isTrue);
      expect(await desktop.invoke<bool>('deliver', post), isTrue);
      expect(posts, 1);
      expect(writes, 0);
      await desktop.invoke<void>('disposeNative');
    },
  );
  test('turning notifications off explicitly clears retained cards', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    var saved = const NotificationPreferences(enabled: true).toMap();
    final configurations = <Map>[];
    messenger.setMockMethodCallHandler(preferences, (call) async {
      if (call.method == 'status') return {'preferences': saved};
      saved = Map<String, bool>.from(call.arguments as Map);
      return null;
    });
    messenger.setMockMethodCallHandler(platform, (call) async {
      switch (call.method) {
        case 'notifications.configure':
          configurations.add(call.arguments as Map);
          return configurations.length;
        case 'notifications.settings':
          return {'permission': 'authorized'};
        case 'window.state':
          return {'focused': false, 'visible': true};
        default:
          return null;
      }
    });
    try {
      await desktop.invoke<void>('account', {'id': 'account'});
      await desktop.status();
      // The runtime configuration is already disabled by quit. An explicit
      // preference change must still clear old cards, including in this state.
      await desktop.invoke<void>('suspendNotifications', {'suspended': true});
      final count = configurations.length;
      await desktop.savePreferences(
        const NotificationPreferences(
          enabled: false,
          sound: false,
          badge: false,
        ),
      );
      expect(configurations.length, greaterThan(count));
      expect(configurations.last['enabled'], isFalse);
      expect(configurations.last['clearDelivered'], isTrue);
    } finally {
      await desktop.invoke<void>('disposeNative');
    }
  });
  for (final explicitRetry in [false, true]) {
    test(
      'single-account preview cleanup recovers on ${explicitRetry ? 'explicit retry' : 'status'}',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        final original = const NotificationPreferences(
          enabled: true,
          previews: true,
        );
        var saved = original.toMap();
        final configurations = <Map>[];
        final posts = <Map>[];
        var fail = false;
        var writes = 0;
        messenger.setMockMethodCallHandler(preferences, (call) async {
          if (call.method == 'status') return {'preferences': saved};
          writes++;
          saved = Map<String, bool>.from(call.arguments as Map);
          return null;
        });
        messenger.setMockMethodCallHandler(platform, (call) async {
          switch (call.method) {
            case 'notifications.configure':
              configurations.add(call.arguments as Map);
              if (fail) {
                throw PlatformException(
                  code: 'failed',
                  message: 'Could not remove delivered cards.',
                );
              }
              return configurations.length;
            case 'notifications.settings':
              return {'permission': 'authorized'};
            case 'window.state':
              return {'focused': false, 'visible': true};
            case 'notifications.post':
              posts.add(call.arguments as Map);
              return true;
            default:
              return null;
          }
        });
        final post = {
          'account': 'account',
          'room': 'room',
          'event': 'blocked-event',
          'title': 'Sender',
          'body': 'Private text',
          'noisy': true,
        };
        try {
          await desktop.invoke<void>('account', {'id': 'account'});
          await desktop.status();
          fail = true;
          await expectLater(
            desktop.savePreferences(original.copyWith(previews: false)),
            throwsA(
              isA<PlatformException>().having(
                (error) => error.message,
                'message',
                'Could not remove delivered cards.',
              ),
            ),
          );
          expect(configurations, hasLength(2));
          expect(configurations.last['clearDelivered'], isTrue);
          expect(saved, original.toMap());
          expect(writes, 0);
          expect(await desktop.invoke<bool>('deliver', post), isFalse);
          expect(posts, isEmpty);

          fail = false;
          final status = explicitRetry
              ? await desktop.savePreferences(original)
              : await desktop.status();
          expect(status.preferences.previews, isTrue);
          expect(configurations, hasLength(3));
          expect(configurations.last['clearDelivered'], isTrue);
          expect(writes, explicitRetry ? 1 : 0);
          await desktop.status();
          expect(configurations, hasLength(3));
          expect(
            await desktop.invoke<bool>('deliver', {
              ...post,
              'event': 'new-event',
            }),
            isTrue,
          );
          expect(posts.single['marker'], 'new-event');
          expect(posts.single['configuration'], 3);
          expect(posts.single['body'], 'Private text');
        } finally {
          await desktop.invoke<void>('disposeNative');
        }
      },
    );
  }

  test(
    'status repairs failed multi-account resume without replaying posts',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final configurations = <Map>[];
      final posts = <Map>[];
      var fail = false;
      var writes = 0;
      messenger.setMockMethodCallHandler(preferences, (call) async {
        if (call.method == 'status') return {'preferences': <String, bool>{}};
        writes++;
        return null;
      });
      messenger.setMockMethodCallHandler(platform, (call) async {
        switch (call.method) {
          case 'notifications.configure':
            configurations.add(call.arguments as Map);
            if (fail) throw PlatformException(code: 'failed');
            return configurations.length;
          case 'notifications.configureScope':
            return 1;
          case 'notifications.settings':
            return {'permission': 'authorized'};
          case 'window.state':
            return {'focused': false, 'visible': true};
          case 'notifications.post':
            posts.add(call.arguments as Map);
            return true;
          default:
            return null;
        }
      });
      final post = {
        'account': 'a',
        'room': 'room',
        'event': 'blocked-event',
        'title': 'Sender',
        'body': 'Private text',
        'noisy': true,
        'preferences': const NotificationPreferences(enabled: true).toMap(),
      };
      try {
        await desktop.invoke<void>('accounts', {
          'ids': ['a', 'b'],
        });
        for (final account in ['a', 'b']) {
          await desktop.invoke<void>('accountPreferences', {
            'account': account,
            'preferences': const NotificationPreferences(enabled: true).toMap(),
          });
        }
        await desktop.invoke<void>('suspendNotifications', {'suspended': true});
        fail = true;
        await expectLater(
          desktop.invoke<void>('suspendNotifications', {'suspended': false}),
          throwsA(isA<PlatformException>()),
        );
        for (final account in ['a', 'b']) {
          expect(
            await desktop.invoke<bool>('deliver', {
              ...post,
              'account': account,
            }),
            isFalse,
          );
        }
        expect(posts, isEmpty);
        fail = false;
        await desktop.status();
        expect(configurations, hasLength(4));
        expect(configurations.last['enabled'], isTrue);
        for (final account in ['a', 'b']) {
          expect(
            await desktop.invoke<bool>('deliver', {
              ...post,
              'account': account,
              'event': 'new-event',
            }),
            isTrue,
          );
        }
        expect(posts.map((post) => post['marker']), ['new-event', 'new-event']);
        expect(writes, 0);
        await desktop.status();
        expect(configurations, hasLength(4));
      } finally {
        await desktop.invoke<void>('disposeNative');
      }
    },
  );

  test(
    'failed account-mode transition cannot hide behind a cached policy',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final saved = const NotificationPreferences(enabled: true).toMap();
      var configurations = 0;
      var fail = false;
      messenger.setMockMethodCallHandler(preferences, (call) async {
        if (call.method == 'status') return {'preferences': saved};
        return null;
      });
      messenger.setMockMethodCallHandler(platform, (call) async {
        switch (call.method) {
          case 'notifications.configure':
            configurations++;
            if (fail) throw PlatformException(code: 'failed');
            return configurations;
          case 'notifications.settings':
            return {'permission': 'authorized'};
          case 'window.state':
            return {'focused': false, 'visible': true};
          default:
            return null;
        }
      });
      try {
        await desktop.invoke<void>('account', {'id': 'a'});
        await desktop.status();
        fail = true;
        await expectLater(
          desktop.invoke<void>('accounts', {
            'ids': ['a', 'b'],
          }),
          throwsA(isA<PlatformException>()),
        );
        expect(configurations, 2);
        fail = false;
        expect((await desktop.status()).preferences.enabled, isTrue);
        expect(configurations, 3);
      } finally {
        await desktop.invoke<void>('disposeNative');
      }
    },
  );

  test('privacy downgrade precedes persistence and concurrent status cannot reapply stale preferences', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    var saved = const NotificationPreferences(
      enabled: true,
      previews: true,
    ).toMap();
    var reads = 0, writes = 0, revisions = 0;
    final started = Completer<void>(), release = Completer<int>();
    final posts = <Map>[];
    messenger.setMockMethodCallHandler(preferences, (call) async {
      if (call.method == 'status') {
        reads++;
        return {'preferences': saved};
      }
      writes++;
      saved = Map<String, bool>.from(call.arguments as Map);
      return null;
    });
    messenger.setMockMethodCallHandler(platform, (call) async {
      switch (call.method) {
        case 'notifications.configure':
          revisions++;
          if (revisions == 2) {
            started.complete();
            return release.future;
          }
          return revisions;
        case 'notifications.settings':
          return {
            'permission': 'authorized',
            'alerts': true,
            'sound': true,
            'badge': true,
          };
        case 'window.state':
          return {'focused': false, 'visible': true};
        case 'notifications.post':
          posts.add(call.arguments as Map);
          return false;
        default:
          return null;
      }
    });
    expect((await desktop.status()).preferences.previews, isTrue);
    expect(
      revisions,
      0,
      reason: 'A settings-only query must not mutate native delivery',
    );
    await desktop.invoke<void>('account', {'id': 'account'});
    await desktop.status();
    final initialReads = reads;
    final saving = desktop.savePreferences(
      const NotificationPreferences(enabled: true),
    );
    await started.future;
    final refresh = desktop.status();
    await desktop.invoke<bool>('deliver', {
      'account': 'account',
      'room': 'room',
      'event': 'event',
      'title': 'Sender — room',
      'body': 'Private fixture body',
      'noisy': true,
    });
    expect(
      reads,
      initialReads,
      reason: 'Refresh waits for the in-flight preference change',
    );
    expect(
      writes,
      0,
      reason: 'Native privacy must be applied before persisting the new choice',
    );
    expect(
      posts,
      isEmpty,
      reason: 'An unacknowledged configuration cannot submit a post',
    );
    release.complete(2);
    expect((await saving).preferences.previews, isFalse);
    expect((await refresh).preferences.previews, isFalse);
    expect(saved['previews'], isFalse);
    expect(revisions, 2);
    await desktop.invoke<bool>('deliver', {
      'account': 'account',
      'room': 'room',
      'event': 'new-event',
      'title': 'Sender — room',
      'body': 'Private fixture body',
      'noisy': true,
    });
    expect(posts.single['configuration'], 2);
    expect(posts.single['title'], 'Bloat');
    expect(posts.single['body'], 'New message');
    // A card without message content names its kind instead.
    await desktop.invoke<bool>('deliver', {
      'account': 'account',
      'room': 'verification-requests',
      'event': 'flow',
      'title': 'Verification request',
      'body': 'A verification request is waiting.',
      'genericBody': 'Verification request',
      'noisy': true,
    });
    expect(posts.last['title'], 'Bloat');
    expect(posts.last['body'], 'Verification request');
    await desktop.invoke<void>('disposeNative');
  });
}
