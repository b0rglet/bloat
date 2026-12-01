import 'dart:async';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:desktop_services/desktop_services.dart' as os;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// Models native field state independently from Dart's text controllers. AutoFill
// can change both native values before sending a change notification.
class _NativeFields {
  _NativeFields(this.id, Map<Object?, Object?> parameters)
    : username = parameters['username']! as String,
      password = parameters['password']! as String,
      revision = parameters['revision']! as int,
      configuration = Map<Object?, Object?>.of(parameters);

  final int id;
  final Map<Object?, Object?> configuration;
  final calls = <MethodCall>[];
  String username, password;
  int revision;
  bool disposed = false;
  Future<Object?> Function()? read;

  MethodChannel get channel =>
      MethodChannel('${os.DesktopCredentialFields.viewType}/$id');

  Map<String, Object> get snapshot => {
    'username': username,
    'password': password,
    'revision': revision,
  };

  Future<Object?> handle(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'configure':
        configuration.addAll(call.arguments as Map);
      case 'setValues':
        final values = call.arguments as Map;
        username = values['username'] as String;
        password = values['password'] as String;
        revision = values['revision'] as int;
      case 'read':
        return read == null ? snapshot : read!();
      case 'dispose':
        disposed = true;
        username = password = '';
    }
    return null;
  }

  Future<void> send(String method, [Object? arguments]) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, arguments),
          ),
          (_) {},
        );
  }

  Future<void> fill({
    required String username,
    required String password,
    bool notify = true,
  }) async {
    this.username = username;
    this.password = password;
    if (notify) await send('changed', snapshot);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const legacyChannel = MethodChannel('dev.slopbot.desktop_services/methods');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final views = <_NativeFields>[];
  final platformCalls = <MethodCall>[];
  final legacyCalls = <MethodCall>[];
  final signIns = <({String server, String username, String password})>[];
  Future<ChatBackend> Function()? signIn;

  void testMacWidgets(
    String description,
    Future<void> Function(WidgetTester) body,
  ) => testWidgets(
    description,
    body,
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  setUp(() {
    views.clear();
    platformCalls.clear();
    legacyCalls.clear();
    signIns.clear();
    signIn = null;
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      platformCalls.add(call);
      if (call.method == 'create') {
        final arguments = call.arguments as Map;
        expect(arguments['viewType'], os.DesktopCredentialFields.viewType);
        final parameters = const StandardMessageCodec().decodeMessage(
          ByteData.sublistView(arguments['params'] as Uint8List),
        ) as Map<Object?, Object?>;
        final native = _NativeFields(arguments['id'] as int, parameters);
        views.add(native);
        messenger.setMockMethodCallHandler(native.channel, native.handle);
      }
      return null;
    });
    messenger.setMockMethodCallHandler(legacyChannel, (call) async {
      legacyCalls.add(call);
      return null;
    });
  });
  tearDown(() {
    for (final native in views) {
      messenger.setMockMethodCallHandler(native.channel, null);
    }
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    messenger.setMockMethodCallHandler(legacyChannel, null);
  });

  Future<void> showLogin(
    WidgetTester tester, {
    VoidCallback? onCancel,
    Size size = const Size(1000, 1200),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      BloatApplication(
        home: LoginScreen(
          signIn:
              ({
                required homeserver,
                required username,
                required password,
              }) async {
                signIns.add((
                  server: homeserver,
                  username: username,
                  password: password,
                ));
                if (signIn != null) return signIn!();
                throw const ChatFailure('Fixture sign-in stopped.');
              },
          onSignedIn: (_) => fail('The fixture never signs in.'),
          onCancel: onCancel,
          browserAvailable: () async => false,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder field(int index) => find.byType(BloatTextFormField).at(index);
  BloatTextFormField fieldWidget(WidgetTester tester, int index) =>
      tester.widget<BloatTextFormField>(field(index));
  os.DesktopCredentialFields nativeWidget(WidgetTester tester) =>
      tester.widget<os.DesktopCredentialFields>(
        find.byType(os.DesktopCredentialFields),
      );
  Finder button(String label) => find.widgetWithText(BloatButton, label);
  Future<void> press(WidgetTester tester, String label) async {
    await tester.ensureVisible(find.text(label));
    await tester.tap(find.text(label));
    await tester.pump();
  }

  testMacWidgets('macOS presents the credential pair directly in the form', (
    tester,
  ) async {
    await showLogin(tester, size: const Size(800, 480));
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    expect(position.maxScrollExtent, 0);
    expect(position.physics.shouldAcceptUserOffset(position), isFalse);
    expect(find.text('Sign in').hitTestable(), findsOneWidget);
    expect(find.text('Continue in browser').hitTestable(), findsOneWidget);
    expect(find.byType(AppKitView), findsOneWidget);
    expect(find.byType(os.DesktopCredentialFields), findsOneWidget);
    expect(find.byType(BloatTextFormField), findsOneWidget);
    expect(fieldWidget(tester, 0).label, 'Homeserver');
    expect(find.text('Use saved password…'), findsNothing);
    expect(
      views.single.configuration['usernameLabel'],
      'Username or Matrix ID',
    );
    expect(views.single.configuration['passwordLabel'], 'Password');
    expect(views.single.configuration['enabled'], isTrue);
    expect(legacyCalls, isEmpty);
    expect(signIns, isEmpty);
  });

  testMacWidgets('AutoFill changes both controls without starting sign-in', (
    tester,
  ) async {
    await showLogin(tester);
    await views.single.fill(
      username: '@fixture:example.test',
      password: 'fixture-only-password',
    );
    await tester.pumpAndSettle();
    expect(
      nativeWidget(tester).usernameController.text,
      '@fixture:example.test',
    );
    expect(
      nativeWidget(tester).passwordController.text,
      'fixture-only-password',
    );
    expect(signIns, isEmpty);
    expect(views.single.calls.where((call) => call.method == 'read'), isEmpty);
    expect(find.text('Sign in'), findsOneWidget);
    expect(legacyCalls, isEmpty);
  });

  testMacWidgets(
    'explicit sign-in snapshots AutoFill before its change event',
    (tester) async {
      await showLogin(tester);
      await tester.enterText(field(0), '  https://chat.example.test  ');
      await views.single.fill(
        username: 'typed-user',
        password: 'typed-password',
      );
      await views.single.fill(
        username: '  @autofilled:example.test  ',
        password: '  autofilled-password  ',
        notify: false,
      );
      expect(nativeWidget(tester).usernameController.text, 'typed-user');
      expect(nativeWidget(tester).passwordController.text, 'typed-password');
      expect(signIns, isEmpty);

      await press(tester, 'Sign in');
      await tester.pumpAndSettle();
      expect(signIns, [
        (
          server: 'https://chat.example.test',
          username: '@autofilled:example.test',
          password: '  autofilled-password  ',
        ),
      ]);
      expect(find.text('Fixture sign-in stopped.'), findsOneWidget);
      expect(
        nativeWidget(tester).passwordController.text,
        '  autofilled-password  ',
      );
      expect(
        views.single.calls.where((call) => call.method == 'read'),
        hasLength(1),
      );
      expect(legacyCalls, isEmpty);
    },
  );

  testMacWidgets('native values participate in required-field validation', (
    tester,
  ) async {
    await showLogin(tester);
    await tester.enterText(field(0), '   ');
    await press(tester, 'Sign in');
    await tester.pumpAndSettle();
    expect(find.text('Enter your homeserver.'), findsOneWidget);
    expect(find.text('Enter your username.'), findsOneWidget);
    expect(signIns, isEmpty);

    await tester.enterText(field(0), 'https://chat.example.test');
    await views.single.fill(username: 'fixture-user', password: '');
    await press(tester, 'Sign in');
    await tester.pumpAndSettle();
    expect(find.text('Enter your homeserver.'), findsNothing);
    expect(find.text('Enter your username.'), findsNothing);
    expect(find.text('Enter your password.'), findsOneWidget);
    expect(signIns, isEmpty);

    await views.single.fill(username: 'fixture-user', password: 'fixture-only');
    await tester.pump();
    expect(signIns, isEmpty);
    await press(tester, 'Sign in');
    await tester.pumpAndSettle();
    expect(find.text('Enter your password.'), findsNothing);
    expect(signIns, hasLength(1));
  });

  testMacWidgets('native Return submission reads the latest credential pair', (
    tester,
  ) async {
    await showLogin(tester);
    await views.single.fill(
      username: 'return-user',
      password: 'return-password',
      notify: false,
    );
    await views.single.send('submit', <String, Object>{});
    await tester.pumpAndSettle();
    expect(signIns.single.username, 'return-user');
    expect(signIns.single.password, 'return-password');
    expect(find.text('Fixture sign-in stopped.'), findsOneWidget);
  });

  testMacWidgets('pending native read and sign-in disable duplicate actions', (
    tester,
  ) async {
    final snapshot = Completer<Object?>();
    final result = Completer<ChatBackend>();
    signIn = () => result.future;
    var wentBack = false;
    await showLogin(tester, onCancel: () => wentBack = true);
    final native = views.single;
    await native.fill(username: 'fixture-user', password: 'fixture-only');
    native.read = () => snapshot.future;
    final submit = tester.widget<BloatButton>(button('Sign in')).onPressed!;
    final browser = tester
        .widget<BloatButton>(button('Continue in browser'))
        .onPressed!;
    submit();
    submit();
    browser();
    await tester.pump();
    expect(native.calls.where((call) => call.method == 'read'), hasLength(1));
    expect(signIns, isEmpty);

    void expectDisabled() {
      expect(fieldWidget(tester, 0).enabled, isFalse);
      expect(nativeWidget(tester).enabled, isFalse);
      expect(native.configuration['enabled'], isFalse);
      for (final widget in tester.widgetList<BloatButton>(
        find.byType(BloatButton),
      )) {
        expect(widget.onPressed, isNull);
      }
      final back = find.byWidgetPredicate(
        (widget) =>
            widget is BloatIconButton &&
            widget.tooltip == 'Back to conversations',
      );
      expect(tester.widget<BloatIconButton>(back).onPressed, isNull);
      expect(tester.widget<PopScope>(find.byType(PopScope)).canPop, isFalse);
    }

    expectDisabled();
    snapshot.complete(native.snapshot);
    await tester.pump();
    expect(signIns, hasLength(1));
    expectDisabled();
    submit();
    browser();
    await native.send('submit', <String, Object>{});
    await tester.pump();
    expect(signIns, hasLength(1));
    expect(native.calls.where((call) => call.method == 'read'), hasLength(1));
    expect(wentBack, isFalse);
    result.completeError(const ChatFailure('Fixture sign-in stopped.'));
    await tester.pumpAndSettle();
    expect(nativeWidget(tester).enabled, isTrue);
    expect(native.configuration['enabled'], isTrue);
    expect(tester.widget<BloatButton>(button('Sign in')).onPressed, isNotNull);
  });

  testMacWidgets('native read errors show a safe error and permit retry', (
    tester,
  ) async {
    await showLogin(tester);
    final native = views.single;
    await native.fill(username: 'fixture-user', password: 'fixture-only');
    native.read = () async => throw PlatformException(
      code: 'failed',
      message: 'Sensitive fixture-only native details',
    );
    await press(tester, 'Sign in');
    await tester.pumpAndSettle();
    expect(signIns, isEmpty);
    expect(find.textContaining('Sensitive fixture-only'), findsNothing);
    expect(
      find.text('Could not read the sign-in fields. Please try again.'),
      findsOneWidget,
    );
    expect(nativeWidget(tester).usernameController.text, 'fixture-user');
    expect(nativeWidget(tester).passwordController.text, 'fixture-only');
    expect(tester.widget<BloatButton>(button('Sign in')).onPressed, isNotNull);
    native.read = null;
    await press(tester, 'Sign in');
    await tester.pumpAndSettle();
    expect(signIns, hasLength(1));
    expect(find.text('Fixture sign-in stopped.'), findsOneWidget);
  });

  testMacWidgets('disposal removes native fields and ignores a late snapshot', (
    tester,
  ) async {
    final snapshot = Completer<Object?>();
    await showLogin(tester);
    final native = views.single;
    await native.fill(username: 'old-user', password: 'old-password');
    final lateValues = native.snapshot;
    native.read = () => snapshot.future;
    await press(tester, 'Sign in');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(native.disposed, isTrue);
    expect(native.username, isEmpty);
    expect(native.password, isEmpty);
    expect(
      platformCalls.any(
        (call) => call.method == 'dispose' && call.arguments == native.id,
      ),
      isTrue,
    );

    await showLogin(tester);
    final replacement = views.last;
    expect(replacement.id, isNot(native.id));
    snapshot.complete(lateValues);
    await native.send('changed', lateValues);
    await tester.pumpAndSettle();
    expect(signIns, isEmpty);
    expect(nativeWidget(tester).usernameController.text, isEmpty);
    expect(nativeWidget(tester).passwordController.text, isEmpty);
    expect(tester.widget<BloatButton>(button('Sign in')).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'other desktops retain conventional fields and explicit password sign-in',
    (tester) async {
      await showLogin(tester);
      expect(find.byType(AppKitView), findsNothing);
      expect(find.byType(os.DesktopCredentialFields), findsNothing);
      expect(find.byType(BloatTextFormField), findsNWidgets(3));
      expect(find.text('Use saved password…'), findsNothing);
      await press(tester, 'Sign in');
      await tester.pumpAndSettle();
      expect(find.text('Enter your username.'), findsOneWidget);
      expect(find.text('Enter your password.'), findsOneWidget);
      await tester.enterText(field(1), '  other-user  ');
      await tester.enterText(field(2), '  other-password  ');
      expect(fieldWidget(tester, 2).obscureText, isTrue);
      await tester.tap(
        find.byWidgetPredicate(
          (widget) =>
              widget is BloatIconButton && widget.tooltip == 'Show password',
        ),
      );
      await tester.pumpAndSettle();
      final revealed = fieldWidget(tester, 2);
      expect(revealed.obscureText, isFalse);
      expect(revealed.autocorrect, isFalse);
      expect(revealed.enableSuggestions, isFalse);
      expect(signIns, isEmpty);
      await press(tester, 'Sign in');
      await tester.pumpAndSettle();
      expect(signIns.single.username, 'other-user');
      expect(signIns.single.password, '  other-password  ');
      expect(find.text('Fixture sign-in stopped.'), findsOneWidget);
      expect(platformCalls, isEmpty);
      expect(legacyCalls, isEmpty);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  // The password must reach only the homeserver of the account it belongs to.
  for (final (typed, username, expected, sent) in [
    // A full Matrix ID with the prefilled default discovers its own server.
    (null, '@alice:example.org', 'example.org', '@alice:example.org'),
    // A typed homeserver can serve a delegated server name and is kept.
    (
      'https://matrix.example.org',
      '@alice:example.org',
      'https://matrix.example.org',
      '@alice:example.org',
    ),
    // A Matrix ID typed without its @ still names its server. It is sent as
    // a full ID: a homeserver qualifies a bare name as its own localpart.
    (null, 'alice:example.org', 'example.org', '@alice:example.org'),
    (
      'https://matrix.example.org',
      'alice:example.org',
      'https://matrix.example.org',
      '@alice:example.org',
    ),
    // The server name keeps its port: without .well-known, sign-in falls
    // back to the client API at that host and port.
    (
      null,
      '@alice:example.org:8448',
      'example.org:8448',
      '@alice:example.org:8448',
    ),
    (null, '@alice:[::1]:8448', '[::1]:8448', '@alice:[::1]:8448'),
    // A bare username has no server of its own.
    (null, 'alice', 'https://matrix.org', 'alice'),
  ]) {
    testWidgets('password sign-in for $username uses $expected', (
      tester,
    ) async {
      await showLogin(tester);
      if (typed != null) await tester.enterText(field(0), typed);
      await tester.enterText(field(1), username);
      await tester.enterText(field(2), 'fixture-only-password');
      await press(tester, 'Sign in');
      await tester.pumpAndSettle();
      expect(signIns, [
        (server: expected, username: sent, password: 'fixture-only-password'),
      ]);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }
}
