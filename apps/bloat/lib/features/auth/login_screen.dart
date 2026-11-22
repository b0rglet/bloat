import 'dart:async';

import 'package:desktop_services/desktop_services.dart' as os;
import 'package:flutter/foundation.dart';
import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';

import '../../app/native_widgets.dart';
import '../../app/mobile_layout.dart';

import '../../core/chat_backend.dart';
import '../../core/models.dart';
import '../../core/native_backend.dart';
import '../about/licenses_panel.dart';

typedef SignIn = Future<ChatBackend> Function({
  required String homeserver,
  required String username,
  required String password,
});

class LoginScreen extends StatefulWidget {
  const LoginScreen({
    super.key,
    required this.signIn,
    required this.onSignedIn,
    this.browserAttempt,
    this.browserAvailable,
    this.onAbout,
    this.onArchives,
    this.onCancel,
  });
  final SignIn signIn;
  final BrowserLoginAttempt Function()? browserAttempt;

  /// Linux browser sign-in needs Bloat's installed desktop entry to receive
  /// the callback. Defaults to the native capability report.
  final Future<bool> Function()? browserAvailable;
  final ValueChanged<ChatBackend> onSignedIn;
  final VoidCallback? onAbout, onArchives;
  final VoidCallback? onCancel;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _form = GlobalKey<FormState>();
  final _nativeCredentials = os.DesktopCredentialFieldsController();
  final _server = TextEditingController(text: 'https://matrix.org');
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _clientId = TextEditingController();
  BrowserLoginAttempt? _browser;
  bool _busy = false;
  bool _obscure = true;
  String? _error;

  bool get _nativeLogin =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  bool _linuxBrowser = false;

  bool get _linux => !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;

  bool get _browserLogin =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          _linux && _linuxBrowser);

  @override
  void initState() {
    super.initState();
    if (!_linux) return;
    final available =
        widget.browserAvailable ??
        () async =>
            (await const os.DesktopServices().capabilities()).authentication;
    unawaited(
      available().then(
        (value) {
          if (mounted && value) setState(() => _linuxBrowser = true);
        },
        onError: (Object _) {
          /* Password sign-in remains available. */
        },
      ),
    );
  }

  Future<void> _browserSignIn() async {
    if (_busy || !_browserLogin) return;
    if (_server.text.trim().isEmpty) {
      setState(() => _error = 'Enter your homeserver.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final attempt = widget.browserAttempt?.call() ?? BrowserLoginAttempt();
    _browser = attempt;
    try {
      final backend = await attempt.start(
        homeserver: _server.text.trim(),
        clientId: _clientId.text.trim(),
      );
      if (!mounted) {
        await backend.shutdown();
        return;
      }
      widget.onSignedIn(backend);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : 'Could not sign in with the browser. Please try again.',
        );
      }
    } finally {
      _browser = null;
      attempt.dispose();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_nativeLogin) {
        // Read both native controls together: AutoFill can update a pair before
        // its individual change notifications have reached Flutter.
        await _nativeCredentials.read();
        if (!mounted) return;
      }
      if (!_form.currentState!.validate()) return;
      final backend = await widget.signIn(
        homeserver: _server.text.trim(),
        username: _username.text.trim(),
        password: _password.text,
      );
      if (!mounted) {
        await backend.shutdown();
        return;
      }
      _password.clear();
      widget.onSignedIn(backend);
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is ChatFailure
              ? error.message
              : error is os.DesktopException
              ? 'Could not read the sign-in fields. Please try again.'
              : 'Could not connect. Check the homeserver and try again.';
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _nativeCredentials.dispose();
    _server.dispose();
    _username.dispose();
    _password.dispose();
    _clientId.dispose();
    unawaited(_browser?.cancel().catchError((Object _, StackTrace _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mobile = defaultTargetPlatform == TargetPlatform.iOS;
    final colors = BloatTheme.of(context).colors;
    final page = PopScope(
      canPop: !_busy,
      child: CupertinoPageScaffold(
        child: Center(
          child: SingleChildScrollView(
            padding: EdgeInsets.all(mobile ? 16 : 40),
            child: SizedBox(
              width: 450,
              child: _LoginSurface(
                child: ColoredBox(
                  color: CupertinoColors.transparent,
                  child: Form(
                    key: _form,
                    child: AutofillGroup(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              if (widget.onCancel != null)
                                BloatIconButton(
                                  tooltip: 'Back to conversations',
                                  onPressed: _busy ? null : widget.onCancel,
                                  icon: const Icon(CupertinoIcons.chevron_back),
                                ),
                              const BloatMark(size: 56),
                              const Spacer(),
                              if (defaultTargetPlatform != TargetPlatform.macOS)
                                BloatIconButton(
                                  tooltip: 'About Bloat',
                                  onPressed:
                                      widget.onAbout ??
                                      () =>
                                          unawaited(showLicensesPanel(context)),
                                  icon: const Icon(
                                    CupertinoIcons.info_circle,
                                    size: 18,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 30),
                          Text(
                            widget.onCancel == null
                                ? 'Welcome to Bloat'
                                : 'Add an account',
                            style: BloatTheme.of(context).text.largeHeading
                                .copyWith(
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: -.8,
                                ),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            mobile ? 'Sign in with your Matrix account.' : 'Your conversations, in one place.\nSign in with your Matrix account.',
                            style: TextStyle(
                              color: colors.secondaryText,
                              height: 1.6,
                            ),
                          ),
                          const SizedBox(height: 32),
                          BloatTextFormField(
                            controller: _server,
                            enabled: !_busy,
                            label: 'Homeserver',
                            leading: Icon(CupertinoIcons.cloud, size: 19),
                            keyboardType: TextInputType.url,
                            autocorrect: false,
                            textInputAction: TextInputAction.next,
                            validator: (value) =>
                                value == null || value.trim().isEmpty
                                ? 'Enter your homeserver.'
                                : null,
                          ),
                          const SizedBox(height: 16),
                          if (_browserLogin)
                            BloatButton.icon(
                              onPressed: _busy ? null : _browserSignIn,
                              icon: const Icon(CupertinoIcons.globe, size: 18),
                              label: const Text('Continue in browser'),
                            ),
                          if (_browser != null)
                            ValueListenableBuilder<bool>(
                              valueListenable: _browser!.canCancel,
                              builder: (context, available, _) =>
                                  BloatTextButton(
                                    onPressed: available
                                        ? () async {
                                            try {
                                              await _browser?.cancel();
                                            } catch (_) {
                                              if (mounted) {
                                                setState(
                                                  () => _error = 'Could not cancel browser sign-in. Please try again.',
                                                );
                                              }
                                            }
                                          }
                                        : null,
                                    child: const Text('Cancel browser sign-in'),
                                  ),
                            ),
                          if (_browserLogin)
                            BloatDisclosure(
                              tilePadding: EdgeInsets.zero,
                              title: const Text(
                                'Advanced browser settings',
                                style: TextStyle(fontSize: 12),
                              ),
                              children: [
                                BloatTextField(
                                  controller: _clientId,
                                  enabled: !_busy,
                                  label:
                                      'Registered OAuth client ID (optional)',
                                  helper: 'Only needed if your homeserver requires pre-registration.',
                                  autocorrect: false,
                                ),
                              ],
                            ),
                          const SizedBox(height: 16),
                          Text(
                            _browserLogin
                                ? 'Or use your password'
                                : _linux
                                ? 'Sign in with your password. Browser sign-in becomes available once Bloat is installed for this desktop.'
                                : 'Sign in with your password. Browser sign-in is not yet available on this platform.',
                            style: TextStyle(
                              color: colors.secondaryText,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 16),
                          if (_nativeLogin)
                            FormField<bool>(
                              initialValue: false,
                              validator: (_) {
                                if (_username.text.trim().isEmpty) {
                                  return 'Enter your username.';
                                }
                                if (_password.text.isEmpty) {
                                  return 'Enter your password.';
                                }
                                return null;
                              },
                              builder: (field) => Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  os.DesktopCredentialFields(
                                    controller: _nativeCredentials,
                                    usernameController: _username,
                                    passwordController: _password,
                                    usernameLabel: 'Username or Matrix ID',
                                    passwordLabel: 'Password',
                                    enabled: !_busy,
                                    dark: colors.brightness == Brightness.dark,
                                    backgroundColor: colors.background,
                                    textColor: colors.text,
                                    borderColor: colors.border,
                                    accentColor: colors.accent,
                                    onChanged: (_) => field.didChange(true),
                                    onSubmitted: _submit,
                                    onError: (_) {
                                      if (!mounted) return;
                                      setState(
                                        () => _error = 'Could not prepare the sign-in fields. Please try again.',
                                      );
                                    },
                                  ),
                                  if (field.errorText != null)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 5),
                                      child: Semantics(
                                        liveRegion: true,
                                        child: Text(
                                          field.errorText!,
                                          style: TextStyle(color: colors.error),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            )
                          else ...[
                            BloatTextFormField(
                              controller: _username,
                              enabled: !_busy,
                              label: 'Username or Matrix ID',
                              leading: Icon(CupertinoIcons.at, size: 19),
                              autofillHints: const [AutofillHints.username],
                              autocorrect: false,
                              textInputAction: TextInputAction.next,
                              validator: (value) =>
                                  value == null || value.trim().isEmpty
                                  ? 'Enter your username.'
                                  : null,
                            ),
                            const SizedBox(height: 16),
                            BloatTextFormField(
                              controller: _password,
                              enabled: !_busy,
                              obscureText: _obscure,
                              label: 'Password',
                              leading: const Icon(
                                CupertinoIcons.lock,
                                size: 19,
                              ),
                              trailing: BloatIconButton(
                                tooltip: _obscure
                                    ? 'Show password'
                                    : 'Hide password',
                                onPressed: _busy
                                    ? null
                                    : () =>
                                          setState(() => _obscure = !_obscure),
                                icon: Icon(
                                  _obscure
                                      ? CupertinoIcons.eye
                                      : CupertinoIcons.eye_slash,
                                  size: 19,
                                ),
                              ),
                              autofillHints: const [AutofillHints.password],
                              onFieldSubmitted: (_) => _submit(),
                              validator: (value) =>
                                  value == null || value.isEmpty
                                  ? 'Enter your password.'
                                  : null,
                            ),
                          ],
                          if (_error != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 18),
                              child: Semantics(
                                liveRegion: true,
                                child: Text(
                                  _error!,
                                  style: TextStyle(
                                    color: colors.error,
                                    height: 1.5,
                                  ),
                                ),
                              ),
                            ),
                          const SizedBox(height: 24),
                          BloatButton(
                            onPressed: _busy ? null : _submit,
                            child: _busy
                                ? const SizedBox.square(
                                    dimension: 18,
                                    child: BloatActivityIndicator(),
                                  )
                                : const Text('Sign in'),
                          ),
                          if (widget.onArchives != null)
                            BloatTextButton(
                              onPressed: widget.onArchives,
                              child: const Text('Search archived messages'),
                            ),
                          const SizedBox(height: 22),
                          Text(
                            'After signing in, open Account settings to verify this device or restore your encryption keys.',
                            style: TextStyle(
                              color: colors.secondaryText,
                              fontSize: 12,
                              height: 1.6,
                            ),
                          ),
                          if (!mobile) ...[
                            const SizedBox(height: 36),
                            Row(
                              children: [
                                Icon(
                                  CupertinoIcons.hammer,
                                  size: 14,
                                  color: colors.secondaryText,
                                ),
                                const SizedBox(width: 7),
                                Text(
                                  'PRIVATE DEVELOPMENT BUILD',
                                  style: TextStyle(
                                    color: colors.secondaryText,
                                    fontSize: 10,
                                    letterSpacing: 1.3,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (!mobile) return page;
    return MobileViewport(
      builder: (context, layout) => Stack(
        children: [Positioned.fromRect(rect: layout.primary, child: page)],
      ),
    );
  }
}

/// Paint the entire card below its controls. A foreground glass edge creates a
/// full-card Flutter overlay that blocks macOS platform-view hit testing.
class _LoginSurface extends StatelessWidget {
  const _LoginSurface({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final foreground = GlassTheme.of(context).foreground;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: GlassSurface(
            borderRadius: BorderRadius.circular(26),
            child: const SizedBox.expand(),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(28),
          child: DefaultTextStyle.merge(
            style: TextStyle(color: foreground),
            child: IconTheme.merge(
              data: IconThemeData(color: foreground, size: 20),
              child: child,
            ),
          ),
        ),
      ],
    );
  }
}
