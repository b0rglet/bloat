import 'dart:async';

import 'package:desktop_services/desktop_services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const codec = StandardMethodCodec();
  final calls = <MethodCall>[];
  late DesktopCredentialFieldsController controller;
  late TextEditingController username, password;
  late MethodChannel channel;
  late Map nativeValues;
  late Map creationParams;
  Future<Object?> Function(MethodCall)? respond;
  final channels = <MethodChannel>[];

  void testMacWidgets(
    String description,
    Future<void> Function(WidgetTester) body,
  ) => testWidgets(
    description,
    body,
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  setUp(() {
    controller = DesktopCredentialFieldsController();
    username = TextEditingController();
    password = TextEditingController();
    respond = null;
    calls.clear();
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method != 'create') return null;
      final arguments = call.arguments as Map;
      expect(arguments['viewType'], DesktopCredentialFields.viewType);
      final bytes = arguments['params'] as Uint8List;
      creationParams = const StandardMessageCodec().decodeMessage(
        ByteData.sublistView(bytes),
      ) as Map;
      nativeValues = {
        'username': creationParams['username'],
        'password': creationParams['password'],
        'revision': creationParams['revision'],
      };
      channel = MethodChannel(
        '${DesktopCredentialFields.viewType}/${arguments['id']}',
      );
      channels.add(channel);
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (respond != null) return respond!(call);
        if (call.method == 'read') return nativeValues;
        if (call.method == 'setValues') {
          nativeValues = Map.of(call.arguments as Map);
        }
        return null;
      });
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    for (final channel in channels) {
      messenger.setMockMethodCallHandler(channel, null);
    }
    channels.clear();
    username.dispose();
    password.dispose();
    controller.dispose();
    debugDefaultTargetPlatformOverride = null;
  });

  Future<void> emit(String method, [Object? arguments]) async {
    final completion = Completer<void>();
    messenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(MethodCall(method, arguments)),
      (_) => completion.complete(),
    );
    await completion.future;
  }

  Widget fields({
    bool enabled = true,
    Color backgroundColor = const Color(0xffffffff),
    ValueChanged<DesktopCredentialValues>? onChanged,
    VoidCallback? onSubmitted,
    ValueChanged<DesktopException>? onError,
  }) => DesktopCredentialFields(
    controller: controller,
    usernameController: username,
    passwordController: password,
    enabled: enabled,
    backgroundColor: backgroundColor,
    onChanged: onChanged,
    onSubmitted: onSubmitted,
    onError: onError,
  );

  Future<void> show(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Center(child: SizedBox(width: 360, child: child)),
        ),
      ),
    );
    await tester.pump();
  }

  void useDesktopLifecycleFocus(WidgetTester tester) {
    // Test bindings normally create their manager before the macOS variant is
    // applied. Construct one now so the real desktop lifecycle observer runs.
    final owner = tester.binding.buildOwner!;
    final previous = owner.focusManager;
    final manager = FocusManager();
    owner.focusManager = manager;
    addTearDown(() {
      owner.focusManager = previous;
      manager.dispose();
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }

  testMacWidgets(
    'system authentication focus changes do not end native editing',
    (tester) async {
      useDesktopLifecycleFocus(tester);
      await show(tester, fields());
      await emit('focusChanged', {'field': 'username'});
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'Native username');
      calls.clear();
      tester.testTextInput.log.clear();

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus,
        FocusManager.instance.rootScope,
      );
      await emit('focusChanged', {'field': null});
      await tester.pump();
      expect(calls, isEmpty);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'Native username');
      expect(calls, isEmpty);
      expect(tester.testTextInput.log, isEmpty);

      // AutoFill can move AppKit's focus to the other field while its panel owns
      // application focus. Returning must not restore the old native target.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      await emit('focusChanged', {'field': 'password'});
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'Native password');
      expect(calls, isEmpty);
      expect(tester.testTextInput.log, isEmpty);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testMacWidgets('focus moved elsewhere while inactive stays there on return', (
    tester,
  ) async {
    useDesktopLifecycleFocus(tester);
    final other = FocusNode(debugLabel: 'Other control');
    addTearDown(other.dispose);
    await show(
      tester,
      Column(
        children: [
          fields(),
          Focus(focusNode: other, child: const SizedBox(height: 20)),
        ],
      ),
    );
    await emit('focusChanged', {'field': 'username'});
    await tester.pump();
    calls.clear();
    tester.testTextInput.log.clear();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    other.requestFocus();
    await tester.pump();
    expect(calls, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(other.hasPrimaryFocus, true);
    expect(calls.map((call) => call.method), ['blur']);
    expect(tester.testTextInput.log, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets('pending handoff cannot refocus over system authentication', (
    tester,
  ) async {
    useDesktopLifecycleFocus(tester);
    final hidden = Completer<void>();
    var hides = 0;
    messenger.setMockMethodCallHandler(SystemChannels.textInput, (call) async {
      if (call.method == 'TextInput.hide') {
        hides++;
        await hidden.future;
      }
      return null;
    });
    addTearDown(tester.testTextInput.register);
    await show(tester, fields());
    await emit('focusChanged', {'field': 'username'});
    await tester.pump();
    calls.clear();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    hidden.complete();
    await tester.pump();
    expect(calls, isEmpty);
    await emit('focusChanged', {'field': 'password'});
    await tester.pump();
    expect(calls, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(calls.single.method, 'focus');
    expect(calls.single.arguments, {'field': 'password'});
    expect(hides, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets(
    'inactive fields still disable and dispose without refocusing',
    (tester) async {
      useDesktopLifecycleFocus(tester);
      await show(tester, fields());
      await emit('focusChanged', {'field': 'username'});
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      calls.clear();
      await show(tester, fields(enabled: false));
      expect(calls.single.method, 'configure');
      expect((calls.single.arguments as Map)['enabled'], false);
      await tester.pumpWidget(const SizedBox());
      expect(calls.last.method, 'dispose');
      calls.clear();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(calls, isEmpty);
    },
  );

  testMacWidgets('native edits update the complete pair before onChanged', (
    tester,
  ) async {
    final seen = <DesktopCredentialValues>[];
    await show(
      tester,
      fields(
        onChanged: (values) {
          expect(username.text, values.username);
          expect(password.text, values.password);
          seen.add(values);
        },
      ),
    );
    expect(creationParams['revision'], 0);
    await emit('changed', {
      'username': 'synthetic-user',
      'password': ' synthetic-secret ',
      'revision': 0,
    });
    expect(seen.single.username, 'synthetic-user');
    expect(seen.single.password, ' synthetic-secret ');
    expect(seen.single.toString(), 'DesktopCredentialValues(<redacted>)');
    expect(calls.where((call) => call.method == 'setValues'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets(
    'submission reads missed AutoFill edits while fields disabled',
    (tester) async {
      await show(tester, fields());
      nativeValues = {
        'username': 'synthetic-autofill',
        'password': ' synthetic-secret ',
        'revision': 0,
      };
      await show(tester, fields(enabled: false));
      final values = await controller.read();
      expect(values.username, 'synthetic-autofill');
      expect(values.password, ' synthetic-secret ');
      expect(username.text, values.username);
      expect(password.text, values.password);
      expect(calls.where((call) => call.method == 'setValues'), isEmpty);
      expect(
        (calls.lastWhere((call) => call.method == 'configure').arguments
            as Map)['enabled'],
        false,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testMacWidgets('style updates do not overwrite unsent native edits', (
    tester,
  ) async {
    await show(tester, fields());
    nativeValues['password'] = 'synthetic-native-edit';
    await show(tester, fields(backgroundColor: const Color(0xff121212)));
    final configure =
        calls.lastWhere((call) => call.method == 'configure').arguments as Map;
    expect(configure['backgroundColor'], 0xff121212);
    expect(configure.containsKey('username'), false);
    expect(configure.containsKey('password'), false);
    expect((await controller.read()).password, 'synthetic-native-edit');
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets('programmatic pair writes coalesce and reject earlier edits', (
    tester,
  ) async {
    await show(tester, fields());
    username.text = 'synthetic-replacement';
    password.text = ' synthetic-replacement-secret ';
    await tester.pump();
    final writes = calls.where((call) => call.method == 'setValues').toList();
    expect(writes, hasLength(1));
    expect(writes.single.arguments, {
      'username': 'synthetic-replacement',
      'password': ' synthetic-replacement-secret ',
      'revision': 2,
    });
    await emit('changed', {
      'username': 'synthetic-stale',
      'password': 'synthetic-stale-secret',
      'revision': 0,
    });
    expect(username.text, 'synthetic-replacement');
    expect(password.text, ' synthetic-replacement-secret ');
    expect((await controller.read()).username, 'synthetic-replacement');
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets('a delayed snapshot cannot restore a cleared password', (
    tester,
  ) async {
    await show(tester, fields());
    final reply = Completer<Object?>();
    respond = (call) async => call.method == 'read' ? reply.future : null;
    final reading = controller.read();
    final failed = expectLater(
      reading,
      throwsA(
        isA<DesktopException>().having(
          (error) => error.code,
          'code',
          DesktopErrorCode.cancelled,
        ),
      ),
    );
    await tester.pump();
    password.text = 'replacement';
    password.clear();
    reply.complete({
      'username': 'synthetic-stale',
      'password': 'synthetic-stale-secret',
      'revision': 0,
    });
    await failed;
    expect(password.text, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets(
    'disposal removes handlers and invalidates a pending snapshot',
    (tester) async {
      await show(tester, fields());
      final reply = Completer<Object?>();
      respond = (call) async => call.method == 'read' ? reply.future : null;
      final failed = expectLater(
        controller.read(),
        throwsA(
          isA<DesktopException>().having(
            (error) => error.code,
            'code',
            DesktopErrorCode.notReady,
          ),
        ),
      );
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      reply.complete({
        'username': 'synthetic-stale',
        'password': 'synthetic-stale-secret',
        'revision': 0,
      });
      await failed;
      expect(calls.where((call) => call.method == 'dispose'), hasLength(1));
      await emit('changed', {
        'username': 'synthetic-stale',
        'password': 'synthetic-stale-secret',
        'revision': 0,
      });
      expect(username.text, isEmpty);
      expect(password.text, isEmpty);
    },
  );

  testMacWidgets('focus and Tab cross both fields and the surrounding form', (
    tester,
  ) async {
    final before = FocusNode(debugLabel: 'Before');
    final after = FocusNode(debugLabel: 'After');
    addTearDown(before.dispose);
    addTearDown(after.dispose);
    await show(
      tester,
      Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Focus(focusNode: before, child: const SizedBox(height: 20)),
          fields(),
          Focus(focusNode: after, child: const SizedBox(height: 20)),
        ],
      ),
    );
    before.requestFocus();
    await tester.pump();
    before.nextFocus();
    await tester.pump();
    expect(calls.lastWhere((call) => call.method == 'focus').arguments, {
      'field': 'username',
    });
    await emit('focusChanged', {'field': 'password'});
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Native password');
    final focusCalls = calls.where((call) => call.method == 'focus').length;
    await emit('focusChanged', {'field': null});
    await tester.pump();
    expect(
      calls.where((call) => call.method == 'focus'),
      hasLength(focusCalls),
    );
    expect(calls.where((call) => call.method == 'blur'), isEmpty);
    await emit('traverse', {'direction': 'next'});
    await tester.pump();
    expect(after.hasPrimaryFocus, true);
    after.previousFocus();
    await tester.pump();
    expect(calls.lastWhere((call) => call.method == 'focus').arguments, {
      'field': 'password',
    });
    await emit('focusChanged', {'field': 'username'});
    await tester.pump();
    await emit('traverse', {'direction': 'previous'});
    await tester.pump();
    expect(before.hasPrimaryFocus, true);
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets('native submit is explicit and ignored while disabled', (
    tester,
  ) async {
    var submissions = 0;
    await show(tester, fields(onSubmitted: () => submissions++));
    await emit('changed', {'username': 'u', 'password': 'p', 'revision': 0});
    expect(submissions, 0);
    await emit('submit');
    expect(submissions, 1);
    await show(
      tester,
      fields(enabled: false, onSubmitted: () => submissions++),
    );
    await emit('submit');
    expect(submissions, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets('native click finishes the prior Flutter text input handoff', (
    tester,
  ) async {
    final previous = FocusNode();
    final previousText = TextEditingController();
    addTearDown(previous.dispose);
    addTearDown(previousText.dispose);
    await show(
      tester,
      Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          EditableText(
            controller: previousText,
            focusNode: previous,
            style: const TextStyle(color: Color(0xff000000), fontSize: 13),
            cursorColor: const Color(0xff000000),
            backgroundCursorColor: const Color(0xff000000),
          ),
          fields(),
        ],
      ),
    );
    previous.requestFocus();
    await tester.pump();
    expect(tester.testTextInput.hasAnyClients, true);
    var restoredAfterHide = false;
    respond = (call) async {
      if (call.method == 'focus') {
        restoredAfterHide =
            !tester.testTextInput.hasAnyClients &&
            tester.testTextInput.log.last.method == 'TextInput.hide';
      }
      return null;
    };
    await emit('focusChanged', {'field': 'username'});
    await tester.pump();
    expect(restoredAfterHide, true);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Native username');
    expect(calls.where((call) => call.method == 'blur'), isEmpty);
    final focusCount = calls.where((call) => call.method == 'focus').length;
    await emit('focusChanged', {'field': 'password'});
    await tester.pump();
    expect(
      calls.where((call) => call.method == 'focus'),
      hasLength(focusCount),
    );
    expect(calls.where((call) => call.method == 'blur'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets('malformed native values fail without exposing payloads', (
    tester,
  ) async {
    final errors = <DesktopException>[];
    await show(tester, fields(onError: errors.add));
    nativeValues = {
      'username': 'synthetic-sensitive-username',
      'password': 9,
      'revision': 0,
    };
    await expectLater(controller.read(), throwsA(isA<DesktopException>()));
    expect(errors.single.toString(), isNot(contains('synthetic-sensitive')));
    expect(username.text, isEmpty);
    expect(password.text, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets('a pending text handoff restores the current native field', (
    tester,
  ) async {
    final hidden = Completer<void>();
    messenger.setMockMethodCallHandler(SystemChannels.textInput, (call) async {
      if (call.method == 'TextInput.hide') await hidden.future;
      return null;
    });
    addTearDown(tester.testTextInput.register);
    await show(tester, fields());
    await emit('focusChanged', {'field': 'username'});
    await tester.pump();
    expect(calls.where((call) => call.method == 'focus'), isEmpty);
    await emit('focusChanged', {'field': 'password'});
    await tester.pump();
    hidden.complete();
    await tester.pump();
    expect(calls.lastWhere((call) => call.method == 'focus').arguments, {
      'field': 'password',
    });
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Native password');
    expect(calls.where((call) => call.method == 'blur'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets('native Tab reveals clipped fields without scroll animation', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await show(
      tester,
      SizedBox(
        height: 120,
        child: SingleChildScrollView(
          controller: scroll,
          child: Column(
            children: [
              const SizedBox(height: 50),
              fields(),
              const SizedBox(height: 80),
            ],
          ),
        ),
      ),
    );
    final viewport = tester.getRect(find.byType(SingleChildScrollView));
    Finder fieldProxy(String label) => find.byWidgetPredicate(
      (widget) => widget is Focus && widget.focusNode?.debugLabel == label,
    );
    expect(
      tester.getRect(fieldProxy('Native username')).bottom,
      lessThan(viewport.bottom),
    );
    expect(
      tester.getRect(fieldProxy('Native password')).bottom,
      greaterThan(viewport.bottom),
    );
    await emit('focusChanged', {'field': 'username'});
    await tester.pump();
    expect(scroll.offset, 0);
    await emit('focusChanged', {'field': 'password'});
    await tester.pump();
    await tester.pump();
    var target = tester.getRect(fieldProxy('Native password'));
    expect(target.top, greaterThanOrEqualTo(viewport.top));
    expect(target.bottom, lessThanOrEqualTo(viewport.bottom));
    expect(scroll.position.isScrollingNotifier.value, false);
    final visibleOffset = scroll.offset;
    await emit('focusChanged', {'field': 'password'});
    await tester.pump();
    expect(scroll.offset, visibleOffset);
    scroll.jumpTo(0);
    await emit('focusChanged', {'field': null});
    await emit('attached', const {});
    await tester.pump();
    await emit('focusChanged', {'field': 'password'});
    await tester.pump();
    expect(scroll.offset, 0);
    scroll.jumpTo(visibleOffset);
    await emit('focusChanged', {'field': 'username'});
    await tester.pump();
    await tester.pump();
    target = tester.getRect(fieldProxy('Native username'));
    expect(target.top, greaterThanOrEqualTo(viewport.top));
    expect(target.bottom, lessThanOrEqualTo(viewport.bottom));
    expect(scroll.position.isScrollingNotifier.value, false);
    await tester.pumpWidget(const SizedBox());
  });

  testMacWidgets('reattachment restores only the current Flutter proxy focus', (
    tester,
  ) async {
    final outside = FocusNode();
    addTearDown(outside.dispose);
    await show(
      tester,
      Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          fields(),
          Focus(focusNode: outside, child: const SizedBox(height: 20)),
        ],
      ),
    );
    await emit('focusChanged', {'field': 'password'});
    await tester.pump();
    var focusCalls = calls.where((call) => call.method == 'focus').length;
    await emit('focusChanged', {'field': null});
    await tester.pump();
    expect(
      calls.where((call) => call.method == 'focus'),
      hasLength(focusCalls),
    );
    await emit('attached', const {});
    await tester.pump();
    expect(
      calls.where((call) => call.method == 'focus'),
      hasLength(focusCalls + 1),
    );
    expect(calls.lastWhere((call) => call.method == 'focus').arguments, {
      'field': 'password',
    });
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Native password');

    await emit('focusChanged', {'field': null});
    focusCalls = calls.where((call) => call.method == 'focus').length;
    outside.requestFocus();
    await emit('attached', const {});
    await tester.pump();
    expect(outside.hasPrimaryFocus, true);
    expect(
      calls.where((call) => call.method == 'focus'),
      hasLength(focusCalls),
    );
    await tester.pumpWidget(const SizedBox());
    await emit('attached', const {});
    await tester.pump();
    expect(
      calls.where((call) => call.method == 'focus'),
      hasLength(focusCalls),
    );
  });
}
