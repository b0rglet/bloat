import 'dart:async';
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

  for (final platform in [TargetPlatform.linux]) {
    test(
      '${platform.name} advertises no capabilities and fails operations explicitly',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        final capabilities = await desktop.capabilities();
        expect(capabilities.notifications, isFalse);
        expect(capabilities.window, isFalse);
        expect(capabilities.files, isFalse);
        expect(capabilities.authentication, isFalse);
        expect(await desktop.events.isEmpty, isTrue);
        await expectLater(
          desktop.files.pick(),
          throwsA(error(DesktopErrorCode.unsupported)),
        );
        expect(calls, isEmpty);
      },
    );
  }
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
