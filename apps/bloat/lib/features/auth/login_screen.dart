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
import '../../platform/mobile_platform.dart';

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
    this.onSignInFailed,
  });
  final SignIn signIn;
  final BrowserLoginAttempt Function()? browserAttempt;

  /// Linux browser sign-in needs Bloat's installed desktop entry to receive
  /// the callback. Defaults to the native capability report.
  final Future<bool> Function()? browserAvailable;
  final ValueChanged<ChatBackend> onSignedIn;
  final VoidCallback? onAbout, onArchives;
  final VoidCallback? onCancel;

  /// Receives each password or browser sign-in error. A sign-in can save its
  /// account and still report a failure.
  final ValueChanged<Object>? onSignInFailed;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _form = GlobalKey<FormState>();
  final _nativeCredentials = os.DesktopCredentialFieldsController();
  static const _defaultServer = 'https://matrix.org';
  final _server = TextEditingController(text: _defaultServer);
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _clientId = TextEditingController();
  BrowserLoginAttempt? _browser;
  bool _busy = false;
  bool _obscure = true;
  bool _showBrowserSettings = false;
  // On Apple platforms browser sign-in uses a private session by default, so
  // the identity provider cannot silently reuse whoever signed in last.
  late bool _privateBrowser =
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.iOS;
  String? _error;

  bool get _nativeLogin =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  bool _linuxBrowser = false;

  bool get _linux => !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;

  bool get _browserLogin =>
      !kIsWeb &&
      (mobilePlatform ||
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
        privateBrowser: _privateBrowser,
      );
      if (!mounted) {
        await backend.shutdown();
        return;
      }
      widget.onSignedIn(backend);
    } catch (error) {
      widget.onSignInFailed?.call(error);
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
      final target = _passwordTarget(_username.text.trim());
      final backend = await widget.signIn(
        homeserver: target.homeserver,
        username: target.username,
        password: _password.text,
      );
      if (!mounted) {
        await backend.shutdown();
        return;
      }
      _password.clear();
      widget.onSignedIn(backend);
    } catch (error) {
      widget.onSignInFailed?.call(error);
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

  /// A full Matrix ID names its own server, also when typed without its @:
  /// a localpart cannot contain a colon. With the prefilled default left in
  /// place, sign in there instead, so its password never reaches an
  /// unrelated default server. Sign-in discovers the homeserver from the
  /// server name's hostname, without its port, as client discovery does. An
  /// ID typed without its @ is sent with it, because a homeserver qualifies
  /// a bare name as its own localpart. A homeserver the user entered is kept
  /// with the username as typed: it can serve a delegated server name.
  ({String homeserver, String username}) _passwordTarget(String username) {
    final server = _server.text.trim();
    final id = username.startsWith('@') ? username.substring(1) : username;
    final separator = id.indexOf(':');
    if (server != _defaultServer ||
        separator <= 0 ||
        separator == id.length - 1) {
      return (homeserver: server, username: username);
    }
    final name = id.substring(separator + 1);
    final end = name.startsWith('[')
        ? name.indexOf(']') + 1
        : name.indexOf(':');
    return (
      homeserver: end > 0 ? name.substring(0, end) : name,
      username: '@$id',
    );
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

  Widget _header(BuildContext context) => Row(
    children: [
      if (widget.onCancel != null)
        BloatIconButton(
          tooltip: 'Back to conversations',
          onPressed: _busy ? null : widget.onCancel,
          icon: const Icon(CupertinoIcons.chevron_back),
        ),
      ExcludeSemantics(
        child: MediaQuery.withNoTextScaling(child: const BloatMark(size: 34)),
      ),
      const SizedBox(width: 10),
      Expanded(
        child: Semantics(
          header: true,
          child: Text(
            widget.onCancel == null ? 'Sign in to Bloat' : 'Add an account',
            style: BloatTheme.of(context).text.heading,
          ),
        ),
      ),
      if (defaultTargetPlatform != TargetPlatform.macOS)
        BloatIconButton(
          tooltip: 'About Bloat',
          onPressed:
              widget.onAbout ?? () => unawaited(showLicensesPanel(context)),
          icon: const Icon(CupertinoIcons.info_circle, size: 18),
        ),
    ],
  );

  Widget _browserActions(bool mobile) {
    final attempt = _browser;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: mobile ? 44 : 0),
                child: BloatButton.icon(
                  style: GlassButtonStyle.secondary,
                  onPressed: _busy ? null : _browserSignIn,
                  icon: attempt == null
                      ? const Icon(CupertinoIcons.globe, size: 17)
                      : const BloatActivityIndicator(),
                  label: const Text('Continue in browser'),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Semantics(
              expanded: _showBrowserSettings,
              child: SizedBox.square(
                dimension: mobile ? 44 : 34,
                child: BloatIconButton(
                  tooltip: 'Advanced browser settings',
                  icon: const Icon(
                    CupertinoIcons.slider_horizontal_3,
                    size: 18,
                  ),
                  onPressed: _busy
                      ? null
                      : () => setState(
                          () => _showBrowserSettings = !_showBrowserSettings,
                        ),
                ),
              ),
            ),
          ],
        ),
        if (_showBrowserSettings)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: BloatTextField(
              controller: _clientId,
              enabled: !_busy,
              label: 'Registered OAuth client ID (optional)',
              helper:
                  'Only needed if your homeserver requires pre-registration.',
              autocorrect: false,
            ),
          ),
        if (_showBrowserSettings &&
            (defaultTargetPlatform == TargetPlatform.macOS ||
                defaultTargetPlatform == TargetPlatform.iOS))
          BloatSwitchTile(
            title: const Text('Use a private browser session'),
            value: _privateBrowser,
            onChanged: _busy
                ? null
                : (value) => setState(() => _privateBrowser = value),
          ),
        if (attempt != null)
          ValueListenableBuilder<bool>(
            valueListenable: attempt.canCancel,
            builder: (context, available, _) => BloatTextButton(
              onPressed: available
                  ? () async {
                      try {
                        await attempt.cancel();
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
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final mobile = mobilePlatform;
    final colors = BloatTheme.of(context).colors;
    return PopScope(
      canPop: !_busy,
      child: BloatCenteredPage(
        child: SingleChildScrollView(
          primary: false,
          physics: const _LoginScrollPhysics(),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: SizedBox(
            width: 420,
            child: _LoginSurface(
              child: Form(
                key: _form,
                child: AutofillGroup(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _header(context),
                      const SizedBox(height: 16),
                      BloatTextFormField(
                        controller: _server,
                        enabled: !_busy,
                        label: 'Homeserver',
                        leading: const Icon(CupertinoIcons.cloud, size: 18),
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                        textInputAction: TextInputAction.next,
                        validator: (value) =>
                            value == null || value.trim().isEmpty
                            ? 'Enter your homeserver.'
                            : null,
                      ),
                      const SizedBox(height: 10),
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
                        const SizedBox(height: 10),
                        BloatTextFormField(
                          controller: _password,
                          enabled: !_busy,
                          obscureText: _obscure,
                          enableSuggestions: false,
                          autocorrect: false,
                          label: 'Password',
                          leading: const Icon(CupertinoIcons.lock, size: 19),
                          trailing: BloatIconButton(
                            tooltip: _obscure
                                ? 'Show password'
                                : 'Hide password',
                            onPressed: _busy
                                ? null
                                : () => setState(() => _obscure = !_obscure),
                            icon: Icon(
                              _obscure
                                  ? CupertinoIcons.eye
                                  : CupertinoIcons.eye_slash,
                              size: 19,
                            ),
                          ),
                          autofillHints: const [AutofillHints.password],
                          onFieldSubmitted: (_) => _submit(),
                          validator: (value) => value == null || value.isEmpty
                              ? 'Enter your password.'
                              : null,
                        ),
                      ],

                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Semantics(
                            liveRegion: true,
                            child: Text(
                              _error!,
                              style: TextStyle(color: colors.error),
                            ),
                          ),
                        ),
                      const SizedBox(height: 14),
                      ConstrainedBox(
                        constraints: BoxConstraints(minHeight: mobile ? 44 : 0),
                        child: BloatButton(
                          onPressed: _busy ? null : _submit,
                          child: _busy && _browser == null
                              ? const SizedBox.square(
                                  dimension: 18,
                                  child: BloatActivityIndicator(),
                                )
                              : const Text('Sign in'),
                        ),
                      ),
                      if (_browserLogin) ...[
                        const SizedBox(height: 6),
                        _browserActions(mobile),
                      ] else if (_linux)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            'Install Bloat for this desktop to enable browser sign-in.',
                            style: BloatTheme.of(context).text.small
                                .copyWith(color: colors.secondaryText),
                          ),
                        ),
                      if (widget.onArchives != null)
                        BloatTextButton(
                          onPressed: widget.onArchives,
                          child: const Text('Search archived messages'),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// Preserve the platform's input physics when the form overflows, including on
// macOS where Bloat's chat views normally allow scrolling at any content size.
class _LoginScrollPhysics extends ScrollPhysics {
  const _LoginScrollPhysics({super.parent});
  @override
  _LoginScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      _LoginScrollPhysics(parent: buildParent(ancestor));
  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) =>
      position.maxScrollExtent > position.minScrollExtent &&
      super.shouldAcceptUserOffset(position);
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
            borderRadius: BorderRadius.circular(16),
            child: const SizedBox.expand(),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(20),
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
