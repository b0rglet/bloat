// Synthetic native-window acceptance. No Matrix sessions or secure storage.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse, ViewFocusEvent;

import 'package:desktop_services/desktop_services.dart' as os;
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import '../app/app_windows.dart';
import '../platform/macos_app_windows.dart';
import '../platform/about_menu.dart';
import '../platform/settings_menu.dart';

const bridge = MethodChannel('dev.slopbot.bloat/windows');
const quit = MethodChannel('dev.slopbot.bloat/quit');
final mode = Platform.environment['BLOAT_WINDOWING_MODE'] ?? 'normal';
final foreground = Platform.environment['BLOAT_WINDOWING_FOREGROUND'] == '1';
final errors = <String>[];
final focusEvents = <Map<String, Object>>[];
final results = <String, Object?>{};
final preference = ValueNotifier(false);
final rendered = <String, bool>{};
final credentials = <String, os.DesktopCredentialFieldsController>{};
final firstBuildWindows = <int, Future<Map>>{};
final aboutFirstBuildWindows = <int, Future<Map>>{};
String? delayedDisposalWindow;

class _FocusObserver extends WidgetsBindingObserver {
  @override
  void didChangeViewFocus(ViewFocusEvent event) {
    focusEvents.add({'viewId': event.viewId, 'state': event.state.name});
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  WidgetsBinding.instance.addObserver(_FocusObserver());
  FlutterError.onError = (details) {
    errors.add(details.exceptionAsString());
    FlutterError.presentError(details);
  };
  if (!foreground) await bridge.invokeMethod<void>('testing.headless');
  final windows = await openAppWindows();
  if (windows == null) {
    throw StateError('Expected the production multi-window host');
  }
  AppLifecycleListener(
    onExitRequested: () async {
      await quit.invokeMethod<void>('begin');
      if (mode == 'stalled_dart') return Completer<AppExitResponse>().future;
      return AppExitResponse.exit;
    },
  );
  windows.onCloseSettings = windows.closeSettings;
  windows.onCloseAbout = windows.closeAbout;
  final menu = SettingsMenu()
    ..attach(() {
      unawaited(windows.showSettings().catchError(_reportWindowError));
      return true;
    });
  final aboutMenu = AboutMenu()
    ..attach(() {
      unawaited(windows.showAbout().catchError(_reportWindowError));
      return true;
    });
  runWidget(
    ListenableBuilder(
      listenable: windows,
      builder: (_, _) => windows.buildWindows(
        main: const _Content('main'),
        settings: const _Content('settings'),
        about: const _Content('about'),
      ),
    ),
  );
  await Future<void>.delayed(const Duration(milliseconds: 600));
  try {
    await _probe(windows);
    results['focusEvents'] = focusEvents;
    results['frameworkErrors'] = errors;
    _check('no_framework_errors', errors.isEmpty);
    stdout.writeln('BLOAT_WINDOWS_RESULT ${jsonEncode(results)}');
    await stdout.flush();
    await bridge.invokeMethod<void>('testing.userQuit', {
      'stallMain': mode == 'stalled_main',
    });
  } catch (error, stack) {
    stderr.writeln('$error\n$stack');
    stdout.writeln(
      'BLOAT_WINDOWS_FAILURE ${jsonEncode({'error': '$error', 'results': results, 'frameworkErrors': errors})}',
    );
    await stdout.flush();
    menu.dispose();
    aboutMenu.dispose();
    exit(2);
  }
}

void _check(String name, bool condition) {
  results[name] = condition;
  if (!condition) throw StateError('Window acceptance failed: $name');
}

void _reportWindowError(Object error, StackTrace stack) {
  FlutterError.reportError(FlutterErrorDetails(exception: error, stack: stack));
}

Future<void> _openFromMenu(
  AppWindows windows,
  String action,
  bool Function() isOpen,
) async {
  final opened = Completer<void>();
  void observe() {
    if (isOpen() && !opened.isCompleted) opened.complete();
  }

  windows.addListener(observe);
  try {
    final sent = await bridge.invokeMethod<bool>('testing.$action');
    _check('${action}_menu_action_dispatched', sent == true);
    await opened.future.timeout(const Duration(seconds: 2));
    _check('${action}_opened_from_native_menu', isOpen());
  } finally {
    windows.removeListener(observe);
  }
}

Future<void> _settle() async {
  WidgetsBinding.instance.scheduleForcedFrame();
  await Future<void>.delayed(const Duration(milliseconds: 180));
}

Future<List<Map>> _snapshot() async =>
    (await bridge.invokeListMethod<dynamic>('testing.snapshot'))!.cast<Map>();

Future<void> _probe(AppWindows windows) async {
  await _settle();
  final initial = await _snapshot();
  results['initial'] = initial;
  _check(
    'main_constraints',
    (initial.single['minimumWidth'] as num) >= 760 &&
        (initial.single['minimumHeight'] as num) >= 560,
  );
  final mainId = initial.single['viewId'] as int;
  final display = await const os.DesktopServices().displayPreferences.read();
  results['display_preferences'] = {
    'reduceTransparency': display.reduceTransparency,
    'alwaysShowScrollbars': display.alwaysShowScrollbars,
  };
  await windows.setAppearance(
    dark: true,
    backgroundArgb: 0xff1e2024,
    glass: true,
  );
  await _settle();
  final materialMain = (await _snapshot()).single;
  _check(
    'native_glass_preserves_flutter_and_window_ownership',
    materialMain['nativeMaterial'] == 'DesktopWindowMaterial' &&
        materialMain['titlebarTransparent'] == false &&
        materialMain['windowBackgroundAlpha'] == 1 &&
        materialMain['windowOpaque'] == false &&
        materialMain['flutterBackgroundAlpha'] == 0 &&
        materialMain['sameEngine'] == true &&
        materialMain['credentialFields'] == 1 &&
        materialMain['currentFlutterContents'] == true,
  );
  await windows.setAppearance(dark: true, backgroundArgb: 0xff111111);
  await _settle();
  final opaqueMain = (await _snapshot()).single;
  _check(
    'opaque_appearance_restores_original_window_backing',
    opaqueMain['nativeMaterial'] != 'DesktopWindowMaterial' &&
        opaqueMain['titlebarTransparent'] == true &&
        opaqueMain['windowOpaque'] == true &&
        opaqueMain['flutterBackgroundAlpha'] == 1 &&
        opaqueMain['sameEngine'] == true &&
        opaqueMain['credentialFields'] == 1,
  );
  await windows.setAppearance(
    dark: true,
    backgroundArgb: 0xff1e2024,
    glass: true,
  );
  final mainCredentials = await credentials['main']!.read();
  _check(
    'main_native_credentials',
    mainCredentials.username == 'main-user' &&
        mainCredentials.password == 'main-password',
  );
  await bridge.invokeMethod<void>('testing.blockPresentation', {
    'blocked': true,
  });
  await _openFromMenu(windows, 'settings', () => windows.settingsOpen);
  final settingsId = windows.settingsViewId!;
  _check(
    'settings_waits_concealed_for_rendered_content',
    (await _snapshot()).singleWhere(
          (window) => window['viewId'] == settingsId,
        )['alpha'] ==
        0,
  );
  await bridge.invokeMethod<void>('testing.blockPresentation', {
    'blocked': false,
  });
  await windows.showSettings().timeout(const Duration(seconds: 2));
  await _settle();
  final settingsCredentials = await credentials['settings']!.read();
  _check(
    'settings_native_credentials',
    settingsCredentials.username == 'settings-user' &&
        settingsCredentials.password == 'settings-password',
  );
  for (var i = 0; i < 10; i++) {
    await bridge.invokeMethod<bool>('testing.settings');
  }
  await _settle();
  _check(
    'settings_singleton',
    windows.settingsViewId == settingsId && (await _snapshot()).length == 2,
  );
  preference.value = true;
  await _settle();
  _check(
    'shared_preference',
    rendered['main'] == true && rendered['settings'] == true,
  );
  final two = await _snapshot();
  final settingsState = two.singleWhere(
    (value) => value['viewId'] == settingsId,
  );
  results['settings_presentation'] = settingsState;
  final firstBuild = await firstBuildWindows[settingsId]!;
  results['settings_first_build_window'] = firstBuild;
  _check(
    'settings_concealed_before_native_show',
    settingsState['visibleBeforeConcealment'] == false &&
        settingsState['alphaAtFirstBind'] == 0,
  );
  _check('settings_concealed_during_first_build', firstBuild['alpha'] == 0);
  _check(
    'settings_positioned_before_reveal',
    jsonEncode(firstBuild['frame']) == jsonEncode(settingsState['frame']) &&
        firstBuild['frame'] != null,
  );
  _check(
    'settings_revealed_after_build',
    settingsState['visible'] == true && settingsState['alpha'] == 1,
  );
  _check(
    'settings_constraints',
    (settingsState['minimumWidth'] as num) >= 480 &&
        (settingsState['minimumHeight'] as num) >= 420,
  );
  _check(
    'both_real_credential_views',
    two.every(
      (window) =>
          window['credentialFields'] == 1 && window['sameEngine'] == true,
    ),
  );
  await bridge.invokeMethod<void>('testing.resize', {'viewId': settingsId});
  await _settle();
  final resized = (await _snapshot()).singleWhere(
    (window) => window['viewId'] == settingsId,
  );
  _check(
    'resizing_bound_settings_keeps_it_visible',
    resized['visible'] == true && resized['alpha'] == 1,
  );
  if (foreground) {
    await bridge.invokeMethod<bool>('testing.makeKey', {'viewId': settingsId});
    await _settle();
    _check(
      'settings_focus',
      (await os.DesktopServices(viewId: settingsId).window.state()).focused &&
          !(await const os.DesktopServices().window.state()).focused,
    );
    await bridge.invokeMethod<void>('testing.type', {
      'viewId': settingsId,
      'secure': false,
    });
    await bridge.invokeMethod<void>('testing.type', {
      'viewId': settingsId,
      'secure': true,
    });
    await _settle();
    final changed = await credentials['settings']!.read();
    final unchanged = await credentials['main']!.read();
    _check(
      'scoped_native_typing',
      changed.username == 'synthetic-window-user' &&
          changed.password == 'synthetic-window-password' &&
          unchanged.username == 'main-user' &&
          unchanged.password == 'main-password',
    );
    await bridge.invokeMethod<bool>('testing.makeKey', {'viewId': mainId});
    await _settle();
    _check(
      'main_focus',
      (await const os.DesktopServices().window.state()).focused &&
          !(await os.DesktopServices(
            viewId: settingsId,
          ).window.state()).focused,
    );
    _check(
      'real_view_focus_events',
      focusEvents.any(
            (event) =>
                event['viewId'] == settingsId && event['state'] == 'focused',
          ) &&
          focusEvents.any(
            (event) => event['viewId'] == mainId && event['state'] == 'focused',
          ),
    );
  }
  // Force slow widget/native-control disposal. The close button must hide the
  // window first, so this work cannot delay the visible response to the click.
  delayedDisposalWindow = 'settings';
  await bridge.invokeMethod<bool>('testing.close', {'viewId': settingsId});
  await _settle();
  _check(
    'native_settings_close',
    !windows.settingsOpen && (await _snapshot()).single['viewId'] == mainId,
  );
  final closeTimes = await bridge.invokeMapMethod<String, num>(
    'testing.closeHideTimes',
  );
  final closeHideMs = closeTimes?['$settingsId'];
  results['settings_close_hide_ms'] = closeHideMs;
  final dispatchTimes = await bridge.invokeMapMethod<String, num>(
    'testing.closeDispatchTimes',
  );
  final closeDispatchMs = dispatchTimes?['$settingsId'];
  results['settings_close_dispatch_ms'] = closeDispatchMs;
  _check(
    'settings_hides_before_slow_disposal',
    // Include AppKit's button dispatch in the visible response budget; the
    // intentionally blocked 350ms disposal must happen after presentation ends.
    closeHideMs != null && closeHideMs < 200,
  );
  for (var i = 0; i < 3; i++) {
    await windows.showSettings();
    await _settle();
    _check(
      'reopen_credentials_$i',
      (await credentials['settings']!.read()).username == 'settings-user',
    );
    await windows.closeSettings();
    await _settle();
  }
  final idleSettingsSamples = <num?>[];
  results['settings_idle_native_close_hide_ms'] = idleSettingsSamples;
  for (var i = 0; i < 3; i++) {
    await windows.showSettings();
    await _settle();
    final idleSettingsId = windows.settingsViewId!;
    final idleCloseMs = await _idleNativeClose(idleSettingsId);
    idleSettingsSamples.add(idleCloseMs);
    _check(
      'idle_native_settings_close_is_prompt_$i',
      idleCloseMs != null && idleCloseMs < 200 && !windows.settingsOpen,
    );
  }
  await windows.showSettings();
  await _settle();
  final retainedSettings = windows.settingsViewId;
  final mainCloseMs = await _idleNativeClose(mainId);
  results['main_idle_native_close_hide_ms'] = mainCloseMs;
  _check(
    'idle_native_main_close_is_prompt',
    mainCloseMs != null && mainCloseMs < 200,
  );
  _check(
    'main_close_hides_without_disposal',
    (await _snapshot()).singleWhere(
              (window) => window['viewId'] == mainId,
            )['visible'] ==
            false &&
        windows.settingsViewId == retainedSettings,
  );
  // No visible main window is available to drive the Settings cleanup frame.
  // Await close directly; don't let _settle's forced frame mask a deadlock.
  await windows.closeSettings().timeout(const Duration(seconds: 2));
  await bridge.invokeMethod<void>('testing.blockPresentation', {
    'blocked': true,
  });
  Object? presentationFailure;
  try {
    await windows.showSettings().timeout(const Duration(seconds: 4));
  } catch (error) {
    presentationFailure = error;
  } finally {
    await bridge.invokeMethod<void>('testing.blockPresentation', {
      'blocked': false,
    });
  }
  final failedOpenWindows = await _snapshot();
  _check(
    'render_timeout_cleans_up_with_main_hidden',
    presentationFailure is PlatformException &&
        presentationFailure.code == 'notReady' &&
        !windows.settingsOpen &&
        failedOpenWindows.length == 1 &&
        failedOpenWindows.single['viewId'] == mainId &&
        failedOpenWindows.single['visible'] == false,
  );
  await windows.showSettings().timeout(const Duration(seconds: 2));
  await _settle();
  final reopenedSettings = windows.settingsViewId;
  _check(
    'settings_reopens_with_main_hidden',
    reopenedSettings != null &&
        reopenedSettings != retainedSettings &&
        (await _snapshot()).singleWhere(
              (window) => window['viewId'] == mainId,
            )['visible'] ==
            false,
  );
  await _probeAbout(windows, mainId, reopenedSettings!);
  await bridge.invokeMethod<void>('testing.reopen');
  await _settle();
  _check(
    'dock_reopen_keeps_owner',
    (await _snapshot()).singleWhere(
              (window) => window['viewId'] == mainId,
            )['visible'] ==
            true &&
        windows.settingsViewId == reopenedSettings,
  );
  results['final'] = await _snapshot();
  final buildStates = await Future.wait(firstBuildWindows.values);
  results['settings_first_build_windows'] = buildStates;
  _check(
    'every_settings_open_stays_concealed_during_build',
    buildStates.length >= 9 &&
        buildStates.every(
          (state) =>
              state['alpha'] == 0 &&
              state['alphaAtFirstBind'] == 0 &&
              state['visibleBeforeConcealment'] == false,
        ),
  );
  _check(
    'hidden_main_settings_revealed_after_build',
    (results['final'] as List<Map>).singleWhere(
          (window) => window['viewId'] == reopenedSettings,
        )['alpha'] ==
        1,
  );
  final readiness = await bridge.invokeMapMethod<String, bool>(
    'testing.presentationReadiness',
  );
  results['settings_rendered_at_reveal'] = readiness;
  _check(
    'every_settings_reveal_has_rendered_content',
    readiness != null &&
        readiness.length >= 9 &&
        readiness.values.every((ready) => ready),
  );
  results['foreground'] = foreground;
}

Future<void> _probeAbout(AppWindows windows, int mainId, int settingsId) async {
  await bridge.invokeMethod<void>('testing.blockPresentation', {
    'blocked': true,
  });
  await _openFromMenu(windows, 'about', () => windows.aboutOpen);
  final firstId = windows.aboutViewId!;
  _check(
    'about_waits_concealed_for_rendered_content',
    (await _snapshot()).singleWhere(
          (window) => window['viewId'] == firstId,
        )['alpha'] ==
        0,
  );
  await bridge.invokeMethod<void>('testing.blockPresentation', {
    'blocked': false,
  });
  await windows.showAbout().timeout(const Duration(seconds: 2));
  for (var i = 0; i < 5; i++) {
    await bridge.invokeMethod<bool>('testing.about');
  }
  await _settle();
  final three = await _snapshot();
  final about = three.singleWhere((window) => window['viewId'] == firstId);
  final firstBuild = await aboutFirstBuildWindows[firstId]!;
  results['about_presentation'] = about;
  results['about_first_build_window'] = firstBuild;
  _check(
    'about_is_independent_singleton',
    windows.aboutViewId == firstId &&
        windows.settingsViewId == settingsId &&
        firstId != settingsId &&
        three.length == 3 &&
        three.every((window) => window['sameEngine'] == true),
  );
  _check(
    'about_menu_keeps_main_hidden',
    three.singleWhere((window) => window['viewId'] == mainId)['visible'] ==
        false,
  );
  _check(
    'about_concealed_and_positioned_before_reveal',
    about['visibleBeforeConcealment'] == false &&
        about['alphaAtFirstBind'] == 0 &&
        firstBuild['alpha'] == 0 &&
        firstBuild['frame'] != null &&
        jsonEncode(firstBuild['frame']) == jsonEncode(about['frame']),
  );
  _check(
    'about_revealed_with_rendered_contents',
    about['visible'] == true &&
        about['alpha'] == 1 &&
        about['firstRevealHasFlutterContents'] == true &&
        about['title'] == 'About Bloat',
  );
  _check(
    'about_constraints',
    (about['minimumWidth'] as num) >= 480 &&
        (about['minimumHeight'] as num) >= 420,
  );
  if (foreground) {
    _check(
      'about_menu_focus_without_main_reveal',
      (await os.DesktopServices(viewId: firstId).window.state()).focused &&
          !(await const os.DesktopServices().window.state()).focused,
    );
  }
  await windows.setAppearance(
    dark: false,
    backgroundArgb: 0xffe7e8e9,
    glass: true,
  );
  _check(
    'appearance_updates_all_three_windows',
    (await _snapshot()).every((window) => window['dark'] == false),
  );
  delayedDisposalWindow = 'about';
  await bridge.invokeMethod<bool>('testing.close', {'viewId': firstId});
  await _settle();
  final hideTimes = await bridge.invokeMapMethod<String, num>(
    'testing.closeHideTimes',
  );
  results['about_close_hide_ms'] = hideTimes?['$firstId'];
  _check(
    'about_hides_before_slow_disposal',
    hideTimes?['$firstId'] != null && hideTimes!['$firstId']! < 200,
  );
  _check(
    'native_about_close_keeps_settings_and_main_owner',
    !windows.aboutOpen &&
        windows.settingsViewId == settingsId &&
        (await _snapshot()).length == 2,
  );

  // Queue a close while the new view is still binding/mounting, then reopen it.
  await Future.wait([
    windows.showAbout(),
    windows.closeAbout(),
    windows.showAbout(),
  ]);
  await _settle();
  final queuedId = windows.aboutViewId!;
  final queued = await _snapshot();
  _check(
    'queued_about_close_reopen_has_one_fresh_view',
    queuedId != firstId &&
        queued.length == 3 &&
        windows.settingsViewId == settingsId &&
        queued.singleWhere((window) => window['viewId'] == queuedId)['dark'] ==
            false,
  );
  final idleMs = await _idleNativeClose(queuedId);
  results['about_idle_native_close_hide_ms'] = idleMs;
  _check(
    'idle_native_about_close_is_prompt',
    idleMs != null &&
        idleMs < 200 &&
        !windows.aboutOpen &&
        windows.settingsViewId == settingsId,
  );

  if (foreground && mode == 'normal') {
    await windows.showAbout();
    final sheetId = windows.aboutViewId!;
    final save = os.DesktopServices(viewId: sheetId).files
        .save('synthetic-about-cancellation.txt', Uint8List.fromList([1]))
        .then<Object?>((value) => value, onError: (Object error) => error);
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    List<Map> sheetWindows;
    do {
      sheetWindows = await _snapshot();
      if (sheetWindows.singleWhere(
            (window) => window['viewId'] == sheetId,
          )['attachedSheet'] ==
          true) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    } while (DateTime.now().isBefore(deadline));
    _check(
      'about_save_sheet_is_scoped_to_about',
      sheetWindows.singleWhere(
                (window) => window['viewId'] == sheetId,
              )['attachedSheet'] ==
              true &&
          sheetWindows
              .where((window) => window['viewId'] != sheetId)
              .every((window) => window['attachedSheet'] == false),
    );
    await windows.closeAbout().timeout(const Duration(seconds: 2));
    final outcome = await save.timeout(const Duration(seconds: 2));
    _check(
      'about_unbind_cancels_its_save_sheet',
      !windows.aboutOpen &&
          windows.settingsViewId == settingsId &&
          (outcome == false ||
              outcome is os.DesktopException &&
                  outcome.code == os.DesktopErrorCode.cancelled),
    );
  }

  // No other visible window may be needed to finish an About teardown frame.
  await bridge.invokeMethod<void>('hide', {'viewId': settingsId});
  await windows.showAbout();
  await windows.closeAbout().timeout(const Duration(seconds: 2));
  _check(
    'about_closes_with_other_windows_hidden',
    !windows.aboutOpen &&
        (await _snapshot()).every((window) => window['visible'] == false),
  );
  await bridge.invokeMethod<void>('testing.blockPresentation', {
    'blocked': true,
  });
  Object? failure;
  try {
    await windows.showAbout().timeout(const Duration(seconds: 4));
  } catch (error) {
    failure = error;
  } finally {
    await bridge.invokeMethod<void>('testing.blockPresentation', {
      'blocked': false,
    });
  }
  _check(
    'about_render_timeout_releases_only_about',
    failure is PlatformException &&
        failure.code == 'notReady' &&
        !windows.aboutOpen &&
        windows.settingsViewId == settingsId &&
        (await _snapshot()).length == 2,
  );
  await windows.showAbout().timeout(const Duration(seconds: 2));
  await windows.showSettings();
  await windows.setAppearance(
    dark: true,
    backgroundArgb: 0xff1e2024,
    glass: true,
  );
  await _settle();
  _check(
    'about_reopens_and_shares_current_appearance',
    windows.aboutViewId != queuedId &&
        (await _snapshot()).every((window) => window['dark'] == true),
  );
  final builds = await Future.wait(aboutFirstBuildWindows.values);
  results['about_first_build_windows'] = builds;
  _check(
    'every_about_open_stays_concealed_during_build',
    builds.length >= 6 &&
        builds.every(
          (state) =>
              state['alpha'] == 0 &&
              state['alphaAtFirstBind'] == 0 &&
              state['visibleBeforeConcealment'] == false,
        ),
  );
  // Leave About and Settings present for every normal/stalled quit run.
  results['about_present_for_quit'] = windows.aboutOpen;
}

Future<num?> _idleNativeClose(int viewId) async {
  _check(
    'idle_native_close_scheduled_$viewId',
    await bridge.invokeMethod<bool>('testing.closeIdle', {'viewId': viewId}) ==
        true,
  );
  // The native timer requests close after 500ms. Do not poll, force frames or
  // send any platform message until this fallback timer: those would wake
  // Dart and conceal an async close waiting on an undrained microtask queue.
  await Future<void>.delayed(const Duration(seconds: 2));
  await _settle();
  final times = await bridge.invokeMapMethod<String, num>(
    'testing.closeHideTimes',
  );
  return times?['$viewId'];
}

class _Content extends StatefulWidget {
  const _Content(this.name);
  final String name;
  @override
  State<_Content> createState() => _ContentState();
}

class _ContentState extends State<_Content> {
  final native = os.DesktopCredentialFieldsController();
  late final username = TextEditingController(text: '${widget.name}-user');
  late final password = TextEditingController(text: '${widget.name}-password');
  bool _recordedFirstBuild = false;
  @override
  void initState() {
    super.initState();
    credentials[widget.name] = native;
  }

  @override
  void dispose() {
    if (widget.name == delayedDisposalWindow) {
      delayedDisposalWindow = null;
      sleep(const Duration(milliseconds: 350));
    }
    if (identical(credentials[widget.name], native)) {
      credentials.remove(widget.name);
    }
    native.dispose();
    username.dispose();
    password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.name != 'main' && !_recordedFirstBuild) {
      _recordedFirstBuild = true;
      final id = View.of(context).viewId;
      final builds = widget.name == 'settings'
          ? firstBuildWindows
          : aboutFirstBuildWindows;
      builds[id] = _snapshot().then(
        (windows) => windows.singleWhere((window) => window['viewId'] == id),
      );
    }
    return CupertinoApp(
      debugShowCheckedModeBanner: false,
      home: CupertinoPageScaffold(
        navigationBar: CupertinoNavigationBar(
          middle: Text('Synthetic ${widget.name} window'),
        ),
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              children: [
                ValueListenableBuilder<bool>(
                  valueListenable: preference,
                  builder: (_, value, _) {
                    rendered[widget.name] = value;
                    return Text('Shared preference: $value');
                  },
                ),
                const SizedBox(height: 20),
                os.DesktopCredentialFields(
                  controller: native,
                  usernameController: username,
                  passwordController: password,
                  onError: (error) => errors.add(error.message),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
