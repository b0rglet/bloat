import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:desktop_services/desktop_services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const desktop = DesktopServices();
  const channel = MethodChannel('dev.slopbot.desktop_services/methods');
  const events = MethodChannel('dev.slopbot.desktop_services/events');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'notifications.configure' ? 1 : null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(events, null);
    debugDefaultTargetPlatformOverride = null;
  });
  Matcher error(DesktopErrorCode code) =>
      isA<DesktopException>().having((e) => e.code, 'code', code);

  test(
    'copy image sends original size and straight RGBA pixels to the desktop',
    () async {
      final bytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgZGL+DwABFAEG1rmmRQAAAABJRU5ErkJggg==',
      );
      await desktop.files.copyImage(bytes);
      expect(calls.single.method, 'files.copyImage');
      expect(calls.single.arguments, {
        'width': 1,
        'height': 1,
        'rgba': [1, 2, 3, 255],
      });
    },
  );

  test(
    'native glass targets its registered window and display preferences decode',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'display.preferences'
            ? {'reduceTransparency': true, 'alwaysShowScrollbars': true}
            : null;
      });
      const window = DesktopServices(viewId: 42);
      await window.window.setGlass(true);
      await window.window.setGlass(false);
      expect(calls.map((call) => call.arguments), [
        {'viewId': 42, 'enabled': true},
        {'viewId': 42, 'enabled': false},
      ]);
      final value = await desktop.displayPreferences.read();
      expect(value.reduceTransparency, isTrue);
      expect(value.alwaysShowScrollbars, isTrue);
      expect(calls.last.method, 'display.preferences');
    },
  );

  test('spelling checks, corrects, learns and ignores through macOS', () async {
    Object? ranges = [0, 3, 9, 13];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'spelling.check' => ranges,
        'spelling.guesses' => ['test', 'set', 7],
        _ => null,
      };
    });
    const text = 'Ths is a tset';
    expect(await desktop.spelling.check(text), const [
      TextRange(start: 0, end: 3),
      TextRange(start: 9, end: 13),
    ]);
    expect(
      await desktop.spelling.guesses(text, const TextRange(start: 9, end: 13)),
      ['test', 'set'],
    );
    await desktop.spelling.learn('Bloat');
    await desktop.spelling.ignore('tset');
    expect(calls.map((call) => call.method), [
      'spelling.check',
      'spelling.guesses',
      'spelling.learn',
      'spelling.ignore',
    ]);
    expect(calls.map((call) => call.arguments), [
      {'text': text},
      {'text': text, 'start': 9, 'end': 13},
      {'word': 'Bloat'},
      {'word': 'tset'},
    ]);
    // Ranges must be ordered, non-empty, paired whole numbers inside the text.
    for (final invalid in <Object?>[
      null,
      [0],
      [0, 3, 2, 5],
      [3, 3],
      [0, 99],
      [0, 'x'],
    ]) {
      ranges = invalid;
      await expectLater(
        desktop.spelling.check(text),
        throwsA(error(DesktopErrorCode.failed)),
        reason: '$invalid',
      );
    }
  });

  for (final platform in [TargetPlatform.linux, TargetPlatform.windows]) {
    test(
      '$platform rejects macOS material, preferences and spelling without native calls',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        await expectLater(
          desktop.window.setGlass(true),
          throwsA(error(DesktopErrorCode.unsupported)),
        );
        await expectLater(
          desktop.displayPreferences.read(),
          throwsA(error(DesktopErrorCode.unsupported)),
        );
        for (final spelling in <Future<Object?> Function()>[
          () => desktop.spelling.check('Ths'),
          () => desktop.spelling.guesses(
            'Ths',
            const TextRange(start: 0, end: 3),
          ),
          () => desktop.spelling.learn('Ths'),
          () => desktop.spelling.ignore('Ths'),
        ]) {
          await expectLater(
            spelling(),
            throwsA(error(DesktopErrorCode.unsupported)),
          );
        }
        expect(calls, isEmpty);
      },
    );
  }

  test(
    'display preference changes reach every view without crossing focus scopes',
    () async {
      messenger.setMockMethodCallHandler(events, (_) async => null);
      final primary = <DesktopEvent>[], secondary = <DesktopEvent>[];
      final first = desktop.events.listen(primary.add);
      final second = const DesktopServices(viewId: 42).events
          .listen(secondary.add);
      await Future<void>.delayed(Duration.zero);
      for (final value in [
        {
          'type': 'displayPreferences',
          'reduceTransparency': true,
          'alwaysShowScrollbars': false,
        },
        {'type': 'focus', 'viewId': 91, 'focused': true},
      ]) {
        await messenger.handlePlatformMessage(
          events.name,
          const StandardMethodCodec().encodeSuccessEnvelope(value),
          (_) {},
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect(primary, hasLength(1));
      expect(secondary, hasLength(1));
      expect(
        (primary.single as DesktopDisplayPreferencesChanged)
            .preferences
            .reduceTransparency,
        isTrue,
      );
      expect(
        (secondary.single as DesktopDisplayPreferencesChanged)
            .preferences
            .alwaysShowScrollbars,
        isFalse,
      );
      await first.cancel();
      await second.cancel();
    },
  );

  group('notification configuration acknowledgements', () {
    const enabled = NotificationConfiguration(enabled: true);
    const disabled = NotificationConfiguration(enabled: false);
    DesktopNotification notification(String scope) => DesktopNotification(
      identifier: '$scope-card',
      scope: scope,
      target: 'target',
      marker: 'marker',
      title: 'Private',
      body: 'New item',
    );
    List<Map> posts() => calls
        .where((call) => call.method == 'notifications.post')
        .map((call) => call.arguments as Map)
        .toList();

    setUp(() async {
      await desktop.notifications.configure(enabled);
      await desktop.notifications.setScope(null);
      calls.clear();
    });
    tearDown(() async {
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      await desktop.dispose();
    });

    test('failed scope cannot reuse an equal global revision or replay a post', () async {
      final reply = Completer<int>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'notifications.configureScope' => reply.future,
          'notifications.post' => true,
          _ => null,
        };
      });
      final configuring = desktop.notifications.configureScope('a', disabled);
      final failure = expectLater(
        configuring,
        throwsA(error(DesktopErrorCode.failed)),
      );
      expect(await desktop.notifications.post(notification('a')), isFalse);
      expect(posts(), isEmpty);
      reply.completeError(PlatformException(code: 'failed'));
      await failure;
      expect(await desktop.notifications.post(notification('a')), isFalse);
      expect(posts(), isEmpty);

      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'notifications.configureScope' ? 1 : true;
      });
      // Native revisions may coincide numerically; only its acknowledgement
      // allows a new post. The two previously rejected payloads stay rejected.
      await desktop.notifications.configureScope('a', enabled);
      expect(posts(), isEmpty);
      expect(await desktop.notifications.post(notification('a')), isTrue);
      expect(posts().single['configuration'], 1);
      expect(posts().single['body'], 'New item');
    });

    test(
      'pending and failed scope leave another acknowledged scope usable',
      () async {
        final rejected = Completer<int>();
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'notifications.configureScope') {
            return (call.arguments as Map)['scope'] == 'a'
                ? rejected.future
                : 34;
          }
          return call.method == 'notifications.post' ? true : null;
        });
        await desktop.notifications.setScopes({'a', 'b'});
        await desktop.notifications.configureScope('b', enabled);
        final failed = expectLater(
          desktop.notifications.configureScope('a', disabled),
          throwsA(error(DesktopErrorCode.failed)),
        );
        expect(await desktop.notifications.post(notification('a')), isFalse);
        expect(await desktop.notifications.post(notification('b')), isTrue);
        rejected.completeError(PlatformException(code: 'failed'));
        await failed;
        expect(await desktop.notifications.post(notification('a')), isFalse);
        expect(await desktop.notifications.post(notification('b')), isTrue);
        expect(posts().map((post) => (post['scope'], post['configuration'])), [
          ('b', 34),
          ('b', 34),
        ]);
      },
    );

    test(
      'pending or failed global configuration blocks acknowledged scopes',
      () async {
        final rejected = Completer<int>();
        var repair = false;
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return switch (call.method) {
            'notifications.configureScope' => 34,
            'notifications.configure' => repair ? 3 : rejected.future,
            'notifications.post' => true,
            _ => null,
          };
        });
        await desktop.notifications.configureScope('a', enabled);
        final failed = expectLater(
          desktop.notifications.configure(disabled),
          throwsA(error(DesktopErrorCode.failed)),
        );
        expect(await desktop.notifications.post(notification('a')), isFalse);
        expect(
          await desktop.notifications.post(notification('unconfigured')),
          isFalse,
        );
        rejected.completeError(PlatformException(code: 'failed'));
        await failed;
        expect(await desktop.notifications.post(notification('a')), isFalse);
        expect(posts(), isEmpty);
        repair = true;
        await desktop.notifications.configure(enabled);
        expect(posts(), isEmpty);
        expect(await desktop.notifications.post(notification('a')), isTrue);
        expect(
          await desktop.notifications.post(notification('unconfigured')),
          isTrue,
        );
        expect(posts().map((post) => post['configuration']), [34, 3]);
      },
    );

    for (final scope in [null, 'a']) {
      final label = scope == null ? 'global' : 'scope';
      Future<void> configure() => scope == null
          ? desktop.notifications.configure(enabled)
          : desktop.notifications.configureScope(scope, enabled);
      final method = scope == null
          ? 'notifications.configure'
          : 'notifications.configureScope';

      test(
        '$label older acknowledgement cannot unblock a newer pending request',
        () async {
          final first = Completer<int>(), second = Completer<int>();
          var configured = 0;
          messenger.setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            if (call.method == method) {
              return ++configured == 1 ? first.future : second.future;
            }
            return call.method == 'notifications.post' ? true : null;
          });
          final older = configure(), newer = configure();
          first.complete(1);
          await older;
          expect(await desktop.notifications.post(notification('a')), isFalse);
          expect(posts(), isEmpty);
          second.complete(1);
          await newer;
          expect(await desktop.notifications.post(notification('a')), isTrue);
          expect(posts().single['configuration'], 1);
        },
      );

      for (final fails in [false, true]) {
        test(
          '$label late ${fails ? 'failure' : 'success'} cannot replace the latest acknowledgement',
          () async {
            final first = Completer<int>(), second = Completer<int>();
            var configured = 0;
            messenger.setMockMethodCallHandler(channel, (call) async {
              calls.add(call);
              if (call.method == method) {
                return ++configured == 1 ? first.future : second.future;
              }
              return call.method == 'notifications.post' ? true : null;
            });
            final older = configure();
            final checked = fails
                ? expectLater(older, throwsA(error(DesktopErrorCode.failed)))
                : older;
            final newer = configure();
            second.complete(3);
            await newer;
            expect(await desktop.notifications.post(notification('a')), isTrue);
            if (fails) {
              first.completeError(PlatformException(code: 'failed'));
            } else {
              first.complete(2);
            }
            await checked;
            expect(await desktop.notifications.post(notification('a')), isTrue);
            expect(posts().map((post) => post['configuration']), [3, 3]);
          },
        );
      }
    }

    test(
      'removed scope cannot regain a stale revision from its late reply',
      () async {
        final reply = Completer<int>();
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return switch (call.method) {
            'notifications.configureScope' => reply.future,
            'notifications.post' => true,
            _ => null,
          };
        });
        await desktop.notifications.setScopes({'a'});
        final older = desktop.notifications.configureScope('a', enabled);
        await desktop.notifications.setScopes({});
        await desktop.notifications.setScopes({'a'});
        reply.complete(41);
        await older;
        expect(await desktop.notifications.post(notification('a')), isTrue);
        expect(posts().single['configuration'], 1);
      },
    );

    test(
      'late global reply cannot revive a revision after engine disposal',
      () async {
        final reply = Completer<int>();
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return switch (call.method) {
            'notifications.configure' => reply.future,
            'notifications.post' => false,
            _ => null,
          };
        });
        final older = desktop.notifications.configure(enabled);
        await desktop.dispose();
        reply.complete(41);
        await older;
        expect(await desktop.notifications.post(notification('a')), isFalse);
        expect(posts().single['configuration'], 0);
      },
    );

    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      test(
        '${platform.name} remains explicitly unsupported after failed configure',
        () async {
          debugDefaultTargetPlatformOverride = platform;
          try {
            await expectLater(
              desktop.notifications.configure(enabled),
              throwsA(error(DesktopErrorCode.unsupported)),
            );
            await expectLater(
              desktop.notifications.post(notification('a')),
              throwsA(error(DesktopErrorCode.unsupported)),
            );
            expect(calls, isEmpty);
          } finally {
            debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
          }
        },
      );
    }
  });

  test('macOS secure records pass an opaque scope independently of window identity', () async {
    const window = DesktopServices(viewId: 42);
    await window.storage.read('account', scope: 'synthetic-owner');
    await window.storage.write(
      'preferences',
      'synthetic-value',
      scope: 'synthetic-owner',
    );
    await window.storage.delete('account', scope: 'synthetic-owner');
    expect(calls.map((call) => call.method), [
      'storage.read',
      'storage.write',
      'storage.delete',
    ]);
    expect(calls.map((call) => call.arguments), [
      {'key': 'account', 'scope': 'synthetic-owner'},
      {
        'key': 'preferences',
        'scope': 'synthetic-owner',
        'value': 'synthetic-value',
      },
      {'key': 'account', 'scope': 'synthetic-owner'},
    ]);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    calls.clear();
    for (final invoke in [
      () => desktop.storage.read('record', scope: 'owner'),
      () => desktop.storage.write('record', 'value', scope: 'owner'),
      () => desktop.storage.delete('record', scope: 'owner'),
    ]) {
      expect(invoke, throwsA(error(DesktopErrorCode.unsupported)));
    }
    expect(calls, isEmpty);
  });

  test('explicit windows route local services while notification and storage stay shared', () async {
    const settings = DesktopServices(viewId: 42);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'capabilities' => {
          'window': true,
          'files': true,
          'authentication': true,
        },
        'window.state' => {'focused': true, 'visible': true},
        'files.pick' || 'files.paste' => [],
        'files.save' => true,
        'authentication.start' => 'private-app:/auth/callback?code=fixture',
        _ => null,
      };
    });
    expect((await settings.capabilities()).window, isTrue);
    expect((await settings.window.state()).focused, isTrue);
    await settings.window.show();
    await settings.window.setAppearance(dark: true, backgroundArgb: 0xff101010);
    await settings.files.pick();
    await settings.files.paste();
    await settings.files.save('fixture.txt', Uint8List.fromList([1]));
    await settings.authentication.authenticate(
      url: Uri.parse('https://example.invalid'),
      callback: Uri.parse('private-app:/auth/callback'),
    );
    expect((calls.last.arguments as Map).containsKey('ephemeral'), isFalse);
    await settings.authentication.authenticate(
      url: Uri.parse('https://example.invalid'),
      callback: Uri.parse('private-app:/auth/callback'),
      ephemeral: true,
    );
    expect((calls.last.arguments as Map)['ephemeral'], isTrue);
    await settings.authentication.cancel();
    await settings.window.close();
    expect(
      calls.map((call) => (call.arguments as Map)['viewId']),
      everyElement(42),
    );
    calls.clear();
    await settings.notifications.setBadge(2);
    await settings.storage.read('fixture');
    expect(
      calls.every((call) => !(call.arguments as Map).containsKey('viewId')),
      isTrue,
    );
    await expectLater(
      settings.dispose(),
      throwsA(error(DesktopErrorCode.invalidInput)),
    );
    expect(calls.where((call) => call.method == 'dispose'), isEmpty);
  });

  test(
    'unavailable explicit views never silently fall back to the primary window',
    () async {
      const settings = DesktopServices(viewId: 42);
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        throw PlatformException(
          code: 'notReady',
          message: 'The desktop window is not registered.',
        );
      });
      await expectLater(
        settings.window.state(),
        throwsA(error(DesktopErrorCode.notReady)),
      );
      expect((calls.single.arguments as Map)['viewId'], 42);
      calls.clear();
      expect(
        () => const DesktopServices(viewId: -1).window.show(),
        throwsA(error(DesktopErrorCode.invalidInput)),
      );
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      expect(
        () => settings.window.show(),
        throwsA(error(DesktopErrorCode.unsupported)),
      );
      expect((await settings.capabilities()).window, isFalse);
      expect(calls, isEmpty);
    },
  );

  test(
    'registered window focus is isolated from primary notification events',
    () async {
      messenger.setMockMethodCallHandler(events, (_) async => null);
      final primary = <DesktopEvent>[], secondary = <DesktopEvent>[];
      final first = desktop.events.listen(primary.add);
      final second = const DesktopServices(viewId: 42).events
          .listen(secondary.add);
      await Future<void>.delayed(Duration.zero);
      for (final event in [
        {'type': 'focus', 'focused': false},
        {'type': 'focus', 'viewId': 42, 'focused': true},
        {'type': 'focus', 'viewId': 91, 'focused': true},
        {'type': 'actionsAvailable'},
      ]) {
        ui.channelBuffers.push(
          events.name,
          const StandardMethodCodec().encodeSuccessEnvelope(event),
          (_) {},
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect(primary.map((event) => event.runtimeType), [
        DesktopFocusChanged,
        NotificationActionsAvailable,
      ]);
      expect((primary.first as DesktopFocusChanged).focused, isFalse);
      expect(secondary, hasLength(1));
      expect((secondary.single as DesktopFocusChanged).viewId, 42);
      expect((secondary.single as DesktopFocusChanged).focused, isTrue);
      await first.cancel();
      await second.cancel();
    },
  );

  test(
    'an implicit scope cannot change between batches of one viewed clear',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final markers = List.generate(1500, (index) => 'event-$index');
      final firstReply = Completer<void>();
      final cleared = <(String?, String)>{};
      String? bound;
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        if (call.method == 'notifications.scope') {
          bound = args['scope'] as String?;
        } else if (call.method == 'notifications.markViewed') {
          final batch = (args['markers'] as List).cast<String>();
          if (batch.length > 1000) throw PlatformException(code: 'limit');
          cleared.addAll(batch.map((marker) => (bound, marker)));
          if (batch.contains(markers.first)) await firstReply.future;
        }
        return null;
      });
      await desktop.notifications.setScope('a');
      final clearing = desktop.notifications.markViewed('room', markers);
      await desktop.notifications.setScope('b');
      firstReply.complete();
      await clearing;
      expect(cleared, unorderedEquals(markers.map((marker) => ('a', marker))));
      expect(bound, 'b');
    },
  );

  test(
    'large viewed clears finish every native batch before succeeding',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final markers = List.generate(1500, (index) => 'event-$index');
      final cleared = <String>{};
      final lastBatch = Completer<void>();
      final reachedLastBatch = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'notifications.markViewed');
        final values = call.arguments as Map;
        expect(values['scope'], 'account');
        expect(values['target'], 'room');
        final batch = (values['markers'] as List).cast<String>();
        if (batch.length > 1000) {
          throw PlatformException(code: 'limit');
        }
        if (batch.contains(markers.last)) {
          reachedLastBatch.complete();
          await lastBatch.future;
        }
        cleared.addAll(batch);
        return null;
      });
      var completed = false;
      final clearing = desktop.notifications
          .markViewed('room', markers, scope: 'account')
          .then((_) => completed = true);
      await Future.any([reachedLastBatch.future, clearing]);
      expect(completed, isFalse);
      expect(cleared, isNot(contains(markers.last)));
      lastBatch.complete();
      await clearing;
      expect(cleared, unorderedEquals(markers));
      expect(completed, isTrue);
    },
  );

  test(
    'multiple opaque scopes preserve independent revisions and scoped cleanup',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'notifications.configure') return 1;
        if (call.method == 'notifications.configureScope') {
          return (call.arguments as Map)['scope'] == 'a' ? 21 : 34;
        }
        if (call.method == 'notifications.post') return true;
        return null;
      });
      await desktop.notifications.configure(
        const NotificationConfiguration(enabled: true),
      );
      await desktop.notifications.setScopes({'a', 'b'});
      await desktop.notifications.configureScope(
        'a',
        const NotificationConfiguration(enabled: true, sound: false),
      );
      await desktop.notifications.configureScope(
        'b',
        const NotificationConfiguration(enabled: true),
      );
      for (final scope in ['a', 'b']) {
        await desktop.notifications.post(
          DesktopNotification(
            identifier: '$scope-card',
            scope: scope,
            target: 'same-room',
            marker: 'same-event',
            title: 'Message',
            body: 'Private',
          ),
        );
      }
      final posts = calls
          .where((call) => call.method == 'notifications.post')
          .toList();
      expect((posts[0].arguments as Map)['configuration'], 21);
      expect((posts[1].arguments as Map)['configuration'], 34);
      await desktop.notifications.updateView(
        suppressedTargets: {'main'},
        scope: 'a',
      );
      await desktop.notifications.markViewed('same-room', [
        'same-event',
      ], scope: 'a');
      await desktop.notifications.clearTarget('same-room', scope: 'a');
      await desktop.notifications.clearScope('a');
      expect(
        calls
            .skip(calls.length - 4)
            .map((call) => (call.arguments as Map)['scope']),
        everyElement('a'),
      );
      await desktop.notifications.setScope('b');
      await desktop.notifications.post(
        const DesktopNotification(
          identifier: 'legacy',
          scope: 'b',
          target: 'room',
          marker: 'next',
          title: 'Message',
          body: 'Private',
        ),
      );
      expect((calls.last.arguments as Map)['configuration'], 1);
    },
  );

  test(
    'Windows reaches implemented services through ordinary platform selection',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'capabilities') {
          return {
            'notifications': true,
            'window': true,
            'authentication': true,
            'files': true,
          };
        }
        if (call.method == 'storage.read') return 'opaque-record';
        return null;
      });
      final capabilities = await desktop.capabilities();
      expect(capabilities.notifications, isTrue);
      expect(capabilities.authentication, isTrue);
      expect(capabilities.files, isTrue);
      await desktop.storage.write('opaque', 'opaque-record');
      expect(await desktop.storage.read('opaque'), 'opaque-record');
      await desktop.storage.delete('opaque');
      await desktop.window.show();
      expect(calls.map((call) => call.method), [
        'capabilities',
        'storage.write',
        'storage.read',
        'storage.delete',
        'window.show',
      ]);
    },
  );

  test(
    'Linux exposes notifications and focus while unsupported services fail',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'capabilities' => {
            'notifications': true,
            'window': true,
            'files': false,
            'authentication': false,
          },
          'window.state' => {'focused': true, 'visible': true},
          'notifications.settings' => {
            'permission': 'authorized',
            'alerts': true,
            'sound': true,
            'badge': false,
          },
          'window.show' => null,
          _ => throw PlatformException(code: 'unsupported'),
        };
      });
      final capabilities = await desktop.capabilities();
      expect(capabilities.notifications, isTrue);
      expect(capabilities.window, isTrue);
      expect(capabilities.files, isFalse);
      expect(capabilities.authentication, isFalse);
      expect((await desktop.window.state()).focused, isTrue);
      expect((await desktop.notifications.settings()).badge, isFalse);
      await desktop.window.show();
      for (final invoke in [
        () => desktop.files.pick(),
        () => desktop.notifications.openSettings(),
        () => desktop.notifications.setBadge(3),
        () => desktop.storage.read('opaque'),
        () => const DesktopServices(viewId: 42).window.show(),
      ]) {
        await expectLater(invoke, throwsA(error(DesktopErrorCode.unsupported)));
      }

      messenger.setMockMethodCallHandler(events, (_) async => null);
      final received = <DesktopEvent>[];
      final subscription = desktop.events.listen(received.add);
      await Future<void>.delayed(Duration.zero);
      for (final event in [
        {'type': 'focus', 'focused': true},
        {'type': 'actionsAvailable', 'newAction': true},
      ]) {
        ui.channelBuffers.push(
          events.name,
          const StandardMethodCodec().encodeSuccessEnvelope(event),
          (_) {},
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect(received, [
        isA<DesktopFocusChanged>(),
        isA<NotificationActionsAvailable>(),
      ]);
      await subscription.cancel();
    },
  );

  test(
    'Android has unscoped storage, browser sign-in and pickers only',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(await desktop.events.isEmpty, isTrue);
      await expectLater(
        desktop.notifications.settings(),
        throwsA(error(DesktopErrorCode.unsupported)),
      );
      await expectLater(
        desktop.files.paste(),
        throwsA(error(DesktopErrorCode.unsupported)),
      );
      expect(
        () => desktop.storage.read('key', scope: 'account'),
        throwsA(error(DesktopErrorCode.unsupported)),
      );
      expect(calls, isEmpty);
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return switch (call.method) {
          'capabilities' => {'authentication': true},
          'authentication.start' => 'demo:/callback?code=fixture',
          'authentication.cancel' || 'files.closeRead' => null,
          'files.pickPhotos' => [
            {'id': 'photo', 'size': 3, 'name': 'a.jpg', 'mime': 'image/jpeg'},
          ],
          'files.read' => Uint8List.fromList([1, 2, 3]),
          'storage.read' => 'stored',
          'storage.write' || 'storage.delete' => null,
          _ => throw MissingPluginException(),
        };
      });
      final capabilities = await desktop.capabilities();
      expect(capabilities.authentication, isTrue);
      expect(capabilities.files, isFalse);
      expect(
        await desktop.authentication.authenticate(
          url: Uri.parse('https://example.org'),
          callback: Uri.parse('demo:/callback'),
        ),
        Uri.parse('demo:/callback?code=fixture'),
      );
      await desktop.authentication.cancel();
      final [photo] = await desktop.files.pickPhotos();
      expect((photo.name, photo.mime, photo.size), ('a.jpg', 'image/jpeg', 3));
      expect(await photo.openRead().toList(), [
        [1, 2, 3],
      ]);
      await photo.close();
      expect(await desktop.storage.read('key'), 'stored');
      await desktop.storage.write('key', 'value');
      await desktop.storage.delete('key');
      expect(calls.map((call) => call.method), [
        'capabilities',
        'authentication.start',
        'authentication.cancel',
        'files.pickPhotos',
        'files.read',
        'files.closeRead',
        'storage.read',
        'storage.write',
        'storage.delete',
      ]);
      expect(calls[1].arguments, {
        'url': 'https://example.org',
        'callback': 'demo:/callback',
      });
      expect(calls[4].arguments, {'id': 'photo', 'offset': 0, 'length': 3});
      expect(calls.skip(6).map((call) => call.arguments), [
        {'key': 'key'},
        {'key': 'key', 'value': 'value'},
        {'key': 'key'},
      ]);
    },
  );

  test('iOS supports browser authentication and file intake', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    messenger.setMockMethodCallHandler(channel, (call) async {
      return switch (call.method) {
        'capabilities' => {'authentication': true},
        'authentication.start' => 'demo:/callback?code=fixture',
        'authentication.cancel' => null,
        'files.pick' => [],
        _ => throw MissingPluginException(),
      };
    });
    final capabilities = await desktop.capabilities();
    expect(capabilities.authentication, isTrue);
    expect(capabilities.notifications, isFalse);
    expect(capabilities.window, isFalse);
    expect(capabilities.files, isFalse);
    expect(
      await desktop.authentication.authenticate(
        url: Uri.parse('https://example.org'),
        callback: Uri.parse('demo:/callback'),
      ),
      Uri.parse('demo:/callback?code=fixture'),
    );
    await desktop.authentication.cancel();
    expect(await desktop.files.pick(), isEmpty);
    await expectLater(
      desktop.files.paste(),
      throwsA(error(DesktopErrorCode.unsupported)),
    );
  });
  test(
    'missing implementation differs from a denied or failed native operation',
    () async {
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => throw MissingPluginException(),
      );
      expect((await desktop.capabilities()).files, isFalse);
      await expectLater(
        desktop.notifications.settings(),
        throwsA(error(DesktopErrorCode.unsupported)),
      );
      for (final code in [
        DesktopErrorCode.denied,
        DesktopErrorCode.cancelled,
        DesktopErrorCode.notReady,
        DesktopErrorCode.failed,
      ]) {
        messenger.setMockMethodCallHandler(
          channel,
          (_) async => throw PlatformException(code: code.name),
        );
        await expectLater(desktop.files.pick(), throwsA(error(code)));
      }
    },
  );
  test(
    'OS acceptance is a boolean, permission settings preserve unknown values',
    () async {
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'notifications.post'
            ? false
            : {'permission': 'future', 'sound': true},
      );
      final settings = await desktop.notifications.settings();
      expect(settings.permission, NotificationPermission.unknown);
      expect(settings.authorized, isFalse);
      expect(settings.sound, isTrue);
      expect(
        await desktop.notifications.post(
          const DesktopNotification(
            identifier: 'n',
            scope: 's',
            target: 't',
            marker: 'm',
            title: 'Private',
            body: 'New item',
          ),
        ),
        isFalse,
      );
    },
  );
  test('privacy invalidation, explicit unbinding and opaque routing survive serialization', () async {
    await desktop.notifications.configure(
      const NotificationConfiguration(enabled: true, clearDelivered: true),
    );
    await desktop.notifications.setScope(null);
    await desktop.notifications.markViewed('target', ['one', 'two']);
    expect(calls[0].arguments, {
      'enabled': true,
      'sound': true,
      'badge': true,
      'clearDelivered': true,
    });
    expect(calls[1].arguments, {'scope': null});
    expect(calls[2].arguments, {
      'target': 'target',
      'markers': ['one', 'two'],
    });
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => [
        {'scope': 'scope', 'target': 'target', 'marker': 'marker'},
      ],
    );
    final action = (await desktop.notifications.takeActions()).single;
    expect(
      (action.scope, action.target, action.marker),
      ('scope', 'target', 'marker'),
    );
  });
  test(
    'visibility context is independent of opaque routing and read cleanup',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'notifications.post' ? true : null;
      });
      await desktop.notifications.updateView(
        suppressedTargets: {'main', 'side'},
      );
      await desktop.notifications.post(
        const DesktopNotification(
          identifier: 'card',
          scope: 'scope',
          target: 'group',
          marker: 'reply',
          visibilityTarget: 'side',
          title: 'Private',
          body: 'New item',
        ),
      );
      await desktop.notifications.markViewed('group', ['reply']);
      expect(calls[0].arguments, {
        'targets': ['main', 'side'],
      });
      final post = calls[1].arguments as Map;
      expect(post['target'], 'group');
      expect(post['visibilityTarget'], 'side');
      expect(post['marker'], 'reply');
      expect(calls[2].arguments, {
        'target': 'group',
        'markers': ['reply'],
      });
      await desktop.notifications.updateView(suppressedTargets: {});
      expect(calls[3].arguments, {'targets': <String>[]});
    },
  );
  test('browser callbacks must match the requested route; remote HTTP never starts', () async {
    final callback = Uri.parse('private-app:/auth/callback');
    await expectLater(
      desktop.authentication.authenticate(
        url: Uri.parse('http://remote.invalid'),
        callback: callback,
      ),
      throwsA(error(DesktopErrorCode.invalidInput)),
    );
    expect(calls, isEmpty);
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => 'other-app:/auth/callback?code=fixture',
    );
    await expectLater(
      desktop.authentication.authenticate(
        url: Uri.parse('https://example.invalid'),
        callback: callback,
      ),
      throwsA(error(DesktopErrorCode.failed)),
    );
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => 'private-app:/auth/callback?code=fixture',
    );
    expect(
      (await desktop.authentication.authenticate(
        url: Uri.parse('https://example.invalid'),
        callback: callback,
      )).query,
      'code=fixture',
    );
  });
  test('pasted pictures are told apart from copied files', () async {
    Future<Uint8List> read(String id, int offset, int length) async =>
        Uint8List(length);
    Future<void> close(String id) async {}
    final files = DesktopFile.decodeSelection(
      [
        {
          'name': 'Clipboard image.png',
          'mime': 'image/png',
          'bytes': Uint8List(1),
          'clipboardImage': true,
        },
        {
          'name': 'Clipboard image.png',
          'mime': 'image/png',
          'id': 'large',
          'size': 4,
          'clipboardImage': true,
        },
        {'name': 'photo.jpg', 'mime': 'image/jpeg', 'bytes': Uint8List(1)},
        {
          'name': 'photo.jpg',
          'mime': 'image/jpeg',
          'id': 'file',
          'size': 4,
          'clipboardImage': 'yes',
        },
      ],
      read: read,
      close: close,
    );
    expect(
      [for (final file in files) file.clipboardImage],
      [true, true, false, false],
    );
  });

  test(
    'malformed and oversized file payloads never become selected files',
    () async {
      for (final value in [
        [
          {'name': 'file', 'mime': 'text/plain', 'bytes': Uint8List(0)},
        ],
        [
          {
            'name': 'file',
            'mime': 'text/plain',
            'bytes': Uint8List(DesktopFile.maximumBytes + 1),
          },
        ],
        List.filled(DesktopFile.maximumCount + 1, {}),
      ]) {
        messenger.setMockMethodCallHandler(channel, (_) async => value);
        await expectLater(
          desktop.files.paste(),
          throwsA(error(DesktopErrorCode.invalidInput)),
        );
      }
      await expectLater(
        desktop.files.save('file', Uint8List(0)),
        throwsA(error(DesktopErrorCode.invalidInput)),
      );
    },
  );
  test('only Linux paste asks for link text, and only for a text handler', () async {
    const link = 'HTTPS://example.invalid/Page';
    Object? reply = const [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return reply;
    });
    final texts = <String>[];
    for (final platform in [TargetPlatform.macOS, TargetPlatform.windows]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(await desktop.files.paste(onText: texts.add), isEmpty);
      expect(calls.removeAt(0).arguments, isNull);
    }
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(await desktop.files.paste(), isEmpty);
    expect(calls.removeAt(0).arguments, isNull);
    expect(texts, isEmpty);

    // The plugin answers a link-only clipboard with its text instead of files.
    reply = link;
    expect(await desktop.files.paste(onText: texts.add), isEmpty);
    expect(calls.removeAt(0).arguments, {'includeText': true});
    expect(texts, [link]);

    // Files are still files when the caller would also accept text.
    reply = [
      {'name': 'a.txt', 'mime': 'text/plain', 'bytes': Uint8List(1)},
    ];
    final files = await desktop.files.paste(onText: texts.add);
    expect(calls.removeAt(0).arguments, {'includeText': true});
    expect(files.single.name, 'a.txt');
    expect(texts, [link]);
  });
  test('drop context is bound explicitly and retained on successful and failed reads', () async {
    await desktop.files.setDropContext(
      const DesktopDropContext(context: 'owner', epoch: 7),
    );
    await desktop.files.setDropContext(null);
    expect(calls.map((call) => call.method), [
      'files.dropContext',
      'files.dropContext',
    ]);
    expect(calls[0].arguments, {
      'context': {'context': 'owner', 'epoch': 7},
    });
    expect(calls[1].arguments, {'context': null});
    expect(
      () => desktop.files.setDropContext(
        const DesktopDropContext(context: '', epoch: 0),
      ),
      throwsA(error(DesktopErrorCode.invalidInput)),
    );
    messenger.setMockMethodCallHandler(events, (_) async => null);
    final received = <DesktopEvent>[];
    final failures = <Object>[];
    final subscription = desktop.events.listen(
      received.add,
      onError: failures.add,
    );
    await Future<void>.delayed(Duration.zero);
    void emit(Map value) => ui.channelBuffers.push(
      events.name,
      const StandardMethodCodec().encodeSuccessEnvelope(value),
      (_) {},
    );
    emit({
      'type': 'files',
      'context': {'context': 'owner', 'epoch': 7},
      'files': [
        {'name': 'file', 'mime': 'text/plain', 'bytes': Uint8List(1)},
      ],
    });
    emit({
      'type': 'dropError',
      'context': {'context': 'owner', 'epoch': 7},
      'message': 'Unreadable file',
    });
    emit({
      'type': 'dropError',
      'context': {'context': 'owner', 'epoch': -1},
      'message': 'Malformed revision',
    });
    await Future<void>.delayed(Duration.zero);
    expect(received, hasLength(2));
    final selected = received[0] as DesktopFilesDropped;
    final failed = received[1] as DesktopDropFailed;
    expect((selected.context.context, selected.context.epoch), ('owner', 7));
    expect(selected.files.single.name, 'file');
    expect((failed.context.context, failed.context.epoch), ('owner', 7));
    expect(failures, [error(DesktopErrorCode.invalidInput)]);
    await subscription.cancel();
  });
  test(
    'event consumers share one subscription and cancellation releases it',
    () async {
      final subscriptions = <String>[];
      messenger.setMockMethodCallHandler(events, (call) async {
        subscriptions.add(call.method);
        return null;
      });
      final first = <DesktopEvent>[], second = <DesktopEvent>[];
      final a = desktop.events.listen(first.add),
          b = desktop.events.listen(second.add);
      await Future<void>.delayed(Duration.zero);
      void emit(Map value) => ui.channelBuffers.push(
        events.name,
        const StandardMethodCodec().encodeSuccessEnvelope(value),
        (_) {},
      );
      emit({'type': 'futureEvent'});
      emit({'type': 'focus', 'focused': false});
      emit({'type': 'actionsAvailable'});
      emit({'type': 'actionsAvailable', 'newAction': false});
      await Future<void>.delayed(Duration.zero);
      expect(first.map((e) => e.runtimeType), [
        DesktopFocusChanged,
        NotificationActionsAvailable,
        NotificationActionsAvailable,
      ]);
      expect(
        first.whereType<NotificationActionsAvailable>().map((e) => e.newAction),
        [true, false],
      );
      expect(second.length, 3);
      await a.cancel();
      expect(subscriptions, ['listen']);
      await b.cancel();
      expect(subscriptions, ['listen', 'cancel']);
    },
  );
}
