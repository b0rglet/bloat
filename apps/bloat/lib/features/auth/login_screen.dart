import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';

import '../../app/native_widgets.dart';

import 'dart:async';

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
    this.onAbout,
  });
  final SignIn signIn;
  final BrowserLoginAttempt Function()? browserAttempt;
  final ValueChanged<ChatBackend> onSignedIn;
  final VoidCallback? onAbout;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _form = GlobalKey<FormState>();
  final _server = TextEditingController(text: 'https://matrix.org');
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _clientId = TextEditingController();
  BrowserLoginAttempt? _browser;
  bool _busy = false;
  bool _obscure = true;
  String? _error;

  Future<void> _browserSignIn() async {
    if (_busy) return;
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
    if (_busy || !_form.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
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
              : 'Could not connect. Check the homeserver and try again.';
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _server.dispose();
    _username.dispose();
    _password.dispose();
    _clientId.dispose();
    unawaited(_browser?.cancel().catchError((Object _, StackTrace _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = BloatTheme.of(context).colors;
    return CupertinoPageScaffold(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(40),
          child: SizedBox(
            width: 450,
            child: GlassSurface(
              borderRadius: BorderRadius.circular(26),
              padding: const EdgeInsets.all(28),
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
                            const BloatMark(size: 56),
                            const Spacer(),
                            BloatIconButton(
                              tooltip: 'About Bloat',
                              onPressed:
                                  widget.onAbout ??
                                  () => unawaited(showLicensesPanel(context)),
                              icon: const Icon(
                                CupertinoIcons.info_circle,
                                size: 18,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 30),
                        Text(
                          'Welcome to Bloat',
                          style: BloatTheme.of(context).text.largeHeading
                              .copyWith(
                                fontWeight: FontWeight.w600,
                                letterSpacing: -.8,
                              ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          'Your conversations, in one place.\nSign in with your Matrix account.',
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
                        BloatButton.icon(
                          onPressed: _busy ? null : _browserSignIn,
                          icon: const Icon(CupertinoIcons.globe, size: 18),
                          label: const Text('Continue in browser'),
                        ),
                        if (_browser != null)
                          ValueListenableBuilder<bool>(
                            valueListenable: _browser!.canCancel,
                            builder: (context, available, _) => BloatTextButton(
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
                              label: 'Registered OAuth client ID (optional)',
                              helper: 'Only needed if your homeserver requires pre-registration.',
                              autocorrect: false,
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'Or use your password',
                          style: TextStyle(
                            color: colors.secondaryText,
                            fontSize: 12,
                          ),
                        ),
                        const SizedBox(height: 16),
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
                          leading: const Icon(CupertinoIcons.lock, size: 19),
                          trailing: BloatIconButton(
                            tooltip: _obscure
                                ? 'Show password'
                                : 'Hide password',
                            onPressed: () =>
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
                          validator: (value) => value == null || value.isEmpty
                              ? 'Enter your password.'
                              : null,
                        ),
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
                        const SizedBox(height: 22),
                        Text(
                          'After signing in, open Account settings to verify this device or restore your encryption keys.',
                          style: TextStyle(
                            color: colors.secondaryText,
                            fontSize: 12,
                            height: 1.6,
                          ),
                        ),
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
                    ),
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
