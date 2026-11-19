import 'dart:async';

import 'package:glass/glass.dart' show GlassTheme;

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/account_backend.dart';
import '../../core/chat_backend.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import 'account_panel.dart';

bool canVerifyUser(ChatBackend? backend, String userId) =>
    backend is UserVerificationBackend &&
    !backend!.isPreview &&
    userId != backend.userId &&
    userId.startsWith('@') &&
    userId.contains(':');

Future<void> showUserVerification(
  BuildContext context, {
  required ChatBackend backend,
  required String userId,
  ChatController? controller,
}) async {
  if (!canVerifyUser(backend, userId)) return;
  final restore = controller?.obscureConversation();
  try {
    await showBloatDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          _UserVerificationRequest(backend: backend, userId: userId),
    );
  } finally {
    restore?.call();
  }
}

/// Capture the owning backend and full identities before any request is sent.
/// Dismissing while acquisition is pending cancels its eventual session.
class _UserVerificationRequest extends StatefulWidget {
  const _UserVerificationRequest({required this.backend, required this.userId});
  final ChatBackend backend;
  final String userId;
  @override
  State<_UserVerificationRequest> createState() =>
      _UserVerificationRequestState();
}

class _UserVerificationRequestState extends State<_UserVerificationRequest> {
  VerificationSession? _session;
  String? _error;
  bool _busy = false;
  bool _dismissed = false;

  void _dismiss() {
    if (!mounted || _dismissed) return;
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    _dismissed = true;
    final navigator = Navigator.of(context);
    if (route.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  }

  Future<void> _request() async {
    if (_busy || !mounted || _dismissed) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final session = await (widget.backend as UserVerificationBackend)
          .requestUserVerification(widget.userId);
      if (!mounted || _dismissed) {
        unawaited(
          Future<void>.sync(() => session.cancel()).catchError((Object _) {}),
        );
        return;
      }
      setState(() => _session = session);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ChatFailure ? error.message : 'Could not start verification. Check your connection and try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_session case final session?) {
      return VerificationDialog(
        session: session,
        localAccountId: widget.backend.userId,
        otherUserId: widget.userId,
      );
    }
    return BloatDialog(
      title: const Text('Verify user'),
      scrollable: true,
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BloatSelectableText('Your account: ${widget.backend.userId}'),
            const SizedBox(height: 8),
            BloatSelectableText('Verify: ${widget.userId}'),
            const SizedBox(height: 16),
            const Text(
              'Send a verification request through a direct conversation. An existing conversation may be reused or a new one created; the person may need to accept its invitation first. Compare the code with this person over a trusted channel, such as in person or a call.',
            ),
            const SizedBox(height: 12),
            const Text(
              'Your own account must be verified and its signing keys available. Use Account security to verify this device or restore your recovery key if needed.',
            ),
            if (_busy)
              const Padding(
                padding: EdgeInsets.only(top: 16),
                child: BloatProgress(
                  semanticsLabel: 'Sending verification request',
                ),
              ),
            if (_error case final error?)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    error,
                    style: TextStyle(
                      color: BloatTheme.of(context).colors.error,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        BloatTextButton(onPressed: _dismiss, child: const Text('Cancel')),
        if (widget.backend is AccountBackend)
          BloatTextButton(
            onPressed: _busy
                ? null
                : () => showBloatDialog<void>(
                    context: context,
                    builder: (_) => AccountPanel(backend: widget.backend),
                  ),
            child: const Text('Account security…'),
          ),
        BloatButton(
          onPressed: _busy ? null : _request,
          child: const Text('Send request'),
        ),
      ],
    );
  }
}

String messageSecurityExplanation(MessageAuthenticity authenticity) =>
    switch (authenticity) {
      MessageAuthenticity.authenticityNotGuaranteed => 'This device does not have enough trusted information to confirm the original sending device. This can happen with restored or forwarded encryption keys. Verifying the person alone may not clear this warning; stronger key information can update the message’s status later.',
      MessageAuthenticity.unknownDevice => 'The sending device is unknown to this account or has been deleted. Check with the sender through a trusted channel before relying on sensitive content. Verifying their identity alone may not establish which device sent this message.',
      MessageAuthenticity.unsignedDevice => 'The sender’s identity has not signed the sending device. Ask the sender to verify that device from a trusted Matrix client. Verifying their identity here may not resolve this device warning.',
      MessageAuthenticity.unverifiedIdentity => 'Matrix linked this message to the sender’s identity. Its encryption session records that identity as unverified. Messages using the same session can keep this status after you verify the sender.',
      MessageAuthenticity.verificationViolation => 'The sender’s identity differs from the one this account previously verified. This may follow an account recovery or reset. Confirm the change with the person through a trusted channel before verifying the new identity.',
      MessageAuthenticity.mismatchedSender => 'The claimed sender does not match the identity associated with the encryption key. Confirm the message with the person through a trusted channel. Verifying an identity does not resolve this mismatch by itself.',
      MessageAuthenticity.sentInClear => 'This message was sent without encryption in an encrypted conversation. Verifying its sender will not encrypt the message or make its contents private.',
      MessageAuthenticity.unknown =>
        'Security information is unavailable for this message.',
      MessageAuthenticity.verified =>
        'The message is associated with a verified identity.',
    };

Future<void> showMessageSecurityDetails(
  BuildContext context, {
  required MessageAuthenticity authenticity,
  required String senderId,
  ChatBackend? backend,
  ChatController? controller,
}) async {
  final restore = controller?.obscureConversation();
  try {
    await showBloatDialog<void>(
      context: context,
      builder: (_) => _MessageSecurityDialog(
        authenticity: authenticity,
        senderId: senderId,
        backend: backend,
      ),
    );
  } finally {
    restore?.call();
  }
}

enum _SecurityPage { details, verifyUser, account }

class _MessageSecurityDialog extends StatefulWidget {
  const _MessageSecurityDialog({
    required this.authenticity,
    required this.senderId,
    required this.backend,
  });

  final MessageAuthenticity authenticity;
  final String senderId;
  final ChatBackend? backend;

  @override
  State<_MessageSecurityDialog> createState() => _MessageSecurityDialogState();
}

class _MessageSecurityDialogState extends State<_MessageSecurityDialog> {
  var _page = _SecurityPage.details;
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BloatTheme.of(context);
    final backend = widget.backend;
    final warning = widget.authenticity.warning;
    final panel = switch (_page) {
      _SecurityPage.verifyUser => PopScope(
        canPop: false,
        child: _UserVerificationRequest(
          backend: backend!,
          userId: widget.senderId,
        ),
      ),
      _SecurityPage.account => AccountPanel(backend: backend!),
      _SecurityPage.details => BloatDialog(
        title: const Text('Message security'),
        content: SizedBox(
          width: 460,
          child: CupertinoScrollbar(
            controller: _scroll,
            thumbVisibility: true,
            child: ScrollConfiguration(
              behavior: ScrollConfiguration.of(context)
                  .copyWith(scrollbars: false),
              child: SingleChildScrollView(
                controller: _scroll,
                padding: const EdgeInsets.only(right: 12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 2, right: 10),
                          child: ExcludeSemantics(
                            child: Icon(
                              warning == null
                                  ? CupertinoIcons.info_circle
                                  : CupertinoIcons.exclamationmark_triangle,
                              size: 20,
                              color: warning == null
                                  ? theme.colors.secondaryText
                                  : theme.colors.error,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            warning ??
                                switch (widget.authenticity) {
                                  MessageAuthenticity.unverifiedIdentity =>
                                    'Sender verification for this message',
                                  MessageAuthenticity.verified =>
                                    'Verified sender identity',
                                  _ => 'Message security information',
                                },
                            style: theme.text.title.copyWith(
                              fontSize: 15,
                              height: 1.35,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      messageSecurityExplanation(widget.authenticity),
                      style: theme.text.body.copyWith(height: 1.5),
                    ),
                    const SizedBox(height: 16),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: theme.colors.mutedSurface,
                        border: Border.all(color: theme.colors.border),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: BloatSelectionArea(
                          child: DefaultTextStyle(
                            style: theme.text.small.copyWith(height: 1.5),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Text('Sender: ${widget.senderId}'),
                                if (backend != null) ...[
                                  const SizedBox(height: 6),
                                  Text('Your account: ${backend.userId}'),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (backend is AccountBackend ||
                        canVerifyUser(backend, widget.senderId)) ...[
                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          if (canVerifyUser(backend, widget.senderId))
                            BloatSecondaryButton(
                              onPressed: () => setState(
                                () => _page = _SecurityPage.verifyUser,
                              ),
                              child: const Text('Verify user…'),
                            ),
                          if (backend is AccountBackend)
                            BloatTextButton(
                              onPressed: () =>
                                  setState(() => _page = _SecurityPage.account),
                              child: const Text('Account security…'),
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
        actions: [
          BloatButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    };
    // Keep the explanation and its next step on one readable surface and route.
    // The caller retains the account and read-obscuring hold until it closes.
    return GlassTheme(
      data: GlassTheme.of(context).copyWith(reduceTransparency: true),
      platform: GlassTheme.platformOf(context),
      child: panel,
    );
  }
}
