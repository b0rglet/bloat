import '../../app/glass_widgets.dart';

import 'dart:async';

import '../../app/native_widgets.dart';

import '../../core/account_backend.dart';
import '../../core/maintenance_backend.dart';
import 'maintenance_panel.dart';
import '../../core/chat_backend.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/notification_coordinator.dart';

class AccountPanel extends StatefulWidget {
  const AccountPanel({
    super.key,
    required this.backend,
    this.notifications,
    this.controller,
  });
  final ChatBackend backend;
  final ChatController? controller;
  final NotificationCoordinator? notifications;
  @override
  State<AccountPanel> createState() => _AccountPanelState();
}

class _AccountPanelState extends State<AccountPanel> {
  SecurityInfo? _security;
  bool _busy = false;
  String? _error;
  AccountBackend? get account => widget.backend is AccountBackend
      ? widget.backend as AccountBackend
      : null;
  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    try {
      final value = await account?.securityStatus();
      await widget.notifications?.refresh();
      if (mounted) setState(() => _security = value);
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    }
  }

  String _message(Object error) => error is ChatFailure
      ? error.message
      : 'Could not complete this action. Check your connection and try again.';
  Future<void> _run(
    Future<void> Function() action, {
    String? failureMessage,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      await _refresh();
    } catch (error) {
      if (mounted) {
        setState(() => _error = failureMessage ?? _message(error));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _verify() => _run(() async {
    final session = await account!.requestVerification();
    if (!mounted) {
      await session.cancel();
      return;
    }
    await showBloatDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => VerificationDialog(session: session),
    );
  });
  Future<void> _recover() async {
    final input = TextEditingController();
    final key = await showBloatDialog<String>(
      context: context,
      builder: (context) => BloatDialog(
        title: const Text('Restore encryption keys'),
        content: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Enter your existing Matrix recovery key or recovery passphrase. This restores your identity and access to backed-up messages.',
              ),
              const SizedBox(height: 20),
              BloatTextField(
                controller: input,
                autofocus: true,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                label: 'Recovery key or passphrase',
                onSubmitted: (value) {
                  if (value.trim().isNotEmpty) Navigator.pop(context, value);
                },
              ),
            ],
          ),
        ),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          BloatButton(
            onPressed: () {
              if (input.text.trim().isNotEmpty) {
                Navigator.pop(context, input.text);
              }
            },
            child: const Text('Restore keys'),
          ),
        ],
      ),
    );
    // The route may still be animating while its TextField is mounted.
    await Future<void>.delayed(const Duration(milliseconds: 250));
    input.clear();
    input.dispose();
    if (key != null && mounted) await _run(() => account!.recoverKeys(key));
  }

  Future<void> _enableRecovery() => _run(() async {
    final key = await account!.enableRecovery();
    if (!mounted) return;
    var saved = false;
    await showBloatDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => PopScope(
          canPop: false,
          child: BloatDialog(
            title: const Text('Save your recovery key'),
            content: SizedBox(
              width: 460,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Keep this key in your password manager or another safe place. You will need it to restore encrypted messages on a new device.',
                  ),
                  const SizedBox(height: 20),
                  BloatSelectableText(
                    key,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 17,
                    ),
                  ),
                  const SizedBox(height: 16),
                  BloatCheckboxTile(
                    contentPadding: EdgeInsets.zero,
                    value: saved,
                    onChanged: (value) => update(() => saved = value ?? false),
                    title: const Text('I saved my recovery key'),
                  ),
                ],
              ),
            ),
            actions: [
              BloatButton(
                onPressed: saved ? () => Navigator.pop(context) : null,
                child: const Text('Done'),
              ),
            ],
          ),
        ),
      ),
    );
  });

  @override
  Widget build(BuildContext context) {
    final notifications = widget.notifications;
    final security = _security;
    return PopScope(
      canPop: !_busy,
      child: BloatDialog(
        title: const Text('Account settings'),
        content: SizedBox(
          width: 540,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                BloatSelectableText(widget.backend.userId),
                if (!widget.backend.isPreview) ...[
                  const SizedBox(height: 10),
                  const Text(
                    'Encrypted messages are shared only with devices signed by their owner’s identity. People without a published identity, or using unsigned devices, may not receive keys. Verify devices in a trusted client; Bloat does not automatically weaken this policy.',
                    style: TextStyle(fontSize: 12),
                  ),
                ],
                if (widget.backend is MaintenanceBackend) ...[
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    children: [
                      BloatTextButton(
                        onPressed: _busy
                            ? null
                            : () => showBloatDialog<void>(
                                context: context,
                                builder: (_) => StoragePanel(
                                  backend: widget.backend as MaintenanceBackend,
                                ),
                              ),
                        child: const Text('Storage…'),
                      ),
                      BloatTextButton(
                        onPressed: _busy
                            ? null
                            : () => showBloatDialog<void>(
                                context: context,
                                builder: (_) => DevicesPanel(
                                  backend: widget.backend as MaintenanceBackend,
                                ),
                              ),
                        child: const Text('Devices…'),
                      ),
                    ],
                  ),
                ],
                if (widget.controller != null &&
                    widget.backend is IncomingVerificationBackend)
                  ValueListenableBuilder<List<DeviceVerificationOffer>>(
                    valueListenable: widget.controller!.verificationOffers,
                    builder: (context, offers, _) => Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final offer in offers)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('Verify another device'),
                                BloatSelectableText(
                                  '${offer.userId}\nDevice: ${offer.deviceId}',
                                ),
                                const Text(
                                  'Accept only if you started verification on this device.',
                                ),
                                Wrap(
                                  spacing: 8,
                                  children: [
                                    BloatTextButton(
                                      onPressed: _busy
                                          ? null
                                          : () => _run(
                                              () =>
                                                  (widget.backend
                                                          as IncomingVerificationBackend)
                                                      .rejectVerificationOffer(
                                                        offer.id,
                                                      ),
                                            ),
                                      child: const Text('Reject'),
                                    ),
                                    BloatButton(
                                      onPressed: _busy
                                          ? null
                                          : () => _run(() async {
                                              final session =
                                                  await (widget.backend
                                                          as IncomingVerificationBackend)
                                                      .acceptVerificationOffer(
                                                        offer.id,
                                                      );
                                              if (!context.mounted) {
                                                await session.cancel();
                                                return;
                                              }
                                              await showBloatDialog<void>(
                                                context: context,
                                                barrierDismissible: false,
                                                builder: (_) =>
                                                    VerificationDialog(
                                                      session: session,
                                                      incoming: true,
                                                    ),
                                              );
                                            }),
                                      child: const Text('Accept'),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                if (widget.controller != null)
                  ValueListenableBuilder<bool>(
                    valueListenable: widget.controller!.shareReadReceipts,
                    builder: (_, value, _) => BloatSwitchTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Share read receipts'),
                      subtitle: const Text(
                        'Let other people see what you have read. Private read progress works with this turned off.',
                      ),
                      value: value,
                      onChanged: widget.controller!.setPublicReadReceipts,
                    ),
                  ),
                const SizedBox(height: 24),
                Text('Encryption', style: BloatTheme.of(context).text.title),
                if (account == null)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Text(
                      'Account security is available when signed in to Matrix.',
                    ),
                  )
                else ...[
                  BloatListRow(
                    padding: EdgeInsets.zero,
                    leading: Icon(
                      security?.verified == true
                          ? CupertinoIcons.checkmark_shield
                          : CupertinoIcons.shield,
                    ),
                    title: Text(
                      security == null
                          ? 'Checking this device…'
                          : security.verified
                          ? 'This device is verified'
                          : 'Verify this device',
                    ),
                    subtitle: Text(
                      security == null
                          ? 'Wait for sync to finish, then refresh.'
                          : 'Device ${security.deviceId}',
                    ),
                    trailing: BloatIconButton(
                      tooltip: 'Refresh security status',
                      onPressed: _busy ? null : () => _run(_refresh),
                      icon: const Icon(CupertinoIcons.arrow_clockwise),
                    ),
                  ),
                  if (security != null && !security.verified)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Text(
                        'This login has not been verified. Verify it from a trusted Matrix client, or restore your existing recovery key to sign this device.',
                        style: BloatTheme.of(context).text.small,
                      ),
                    ),
                  if (security?.verified != true)
                    BloatSecondaryButton.icon(
                      onPressed: _busy ? null : _verify,
                      icon: const Icon(
                        CupertinoIcons.desktopcomputer,
                        size: 18,
                      ),
                      label: const Text('Verify with another device'),
                    ),
                  const SizedBox(height: 12),
                  Text(switch (security?.recovery) {
                    'enabled' => 'Recovery is enabled. Your encryption keys can be restored on another device.',
                    'incomplete' => 'Recovery needs attention. Restore your existing recovery key to finish setup.',
                    'disabled' => 'Recovery is not enabled on this device.',
                    _ => 'Recovery status is not available yet. Wait for sync and refresh.',
                  }),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      BloatSecondaryButton(
                        onPressed: _busy ? null : _recover,
                        child: const Text('Restore existing keys'),
                      ),
                      if (security?.recovery == 'disabled' &&
                          security?.verified == true)
                        BloatSecondaryButton(
                          onPressed: _busy ? null : _enableRecovery,
                          child: const Text('Set up recovery'),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 24),
                const BloatDivider(),
                const SizedBox(height: 16),
                Text(
                  'Desktop notifications',
                  style: BloatTheme.of(context).text.title,
                ),
                if (notifications == null || account == null)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Text('Notifications are available when signed in.'),
                  )
                else
                  ValueListenableBuilder(
                    valueListenable: notifications.status,
                    builder: (context, status, _) {
                      final prefs = status.preferences;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 8),
                          const Text(
                            'Matrix mute and notification rules apply. The conversation you are reading stays quiet. Your system controls alert delivery.',
                          ),
                          BloatSwitchTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Enable notifications'),
                            value: prefs.enabled,
                            onChanged: _busy
                                ? null
                                : (value) => _run(
                                    () => notifications.preferences(
                                      prefs.copyWith(enabled: value),
                                      requestPermission:
                                          value &&
                                          status.permission == 'notDetermined',
                                    ),
                                  ),
                          ),
                          if (prefs.enabled && !status.authorized) ...[
                            const Text(
                              'Notifications are blocked by your system. Allow Bloat in notification settings.',
                            ),
                            BloatTextButton(
                              onPressed: _busy
                                  ? null
                                  : () => _run(
                                      () => notifications.desktop.invoke<void>(
                                        'notificationSettings',
                                      ),
                                      failureMessage: 'Could not open notification settings. Open your system notification settings manually.',
                                    ),
                              child: const Text('Open notification settings'),
                            ),
                          ],
                          BloatSwitchTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text(
                              'Show names and message previews',
                            ),
                            subtitle: const Text(
                              'Names and content are hidden by default; your system retains notification routing metadata',
                            ),
                            value: prefs.previews,
                            onChanged: _busy
                                ? null
                                : (value) => _run(
                                    () => notifications.preferences(
                                      prefs.copyWith(previews: value),
                                    ),
                                  ),
                          ),
                          BloatSwitchTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Play notification sounds'),
                            value: prefs.sound,
                            onChanged: _busy
                                ? null
                                : (value) => _run(
                                    () => notifications.preferences(
                                      prefs.copyWith(sound: value),
                                    ),
                                  ),
                          ),
                          BloatSwitchTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Unread count on app icon'),
                            value: prefs.badge,
                            onChanged: _busy
                                ? null
                                : (value) => _run(
                                    () => notifications.preferences(
                                      prefs.copyWith(badge: value),
                                    ),
                                  ),
                          ),
                          BloatSwitchTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Only highlighted messages'),
                            value: prefs.mentionsOnly,
                            onChanged: _busy
                                ? null
                                : (value) => _run(
                                    () => notifications.preferences(
                                      prefs.copyWith(mentionsOnly: value),
                                    ),
                                  ),
                          ),
                          const SizedBox(height: 10),
                          const Text(
                            'Minimize Bloat to keep syncing in the background. Notifications stop when you quit the app.',
                            style: TextStyle(fontSize: 12),
                          ),
                        ],
                      );
                    },
                  ),
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.only(top: 16),
                    child: BloatProgress(),
                  ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: BloatTheme.of(context).colors.error,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          BloatTextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }
}

class VerificationDialog extends StatefulWidget {
  const VerificationDialog({
    super.key,
    required this.session,
    this.incoming = false,
  });
  final VerificationSession session;
  final bool incoming;
  @override
  State<VerificationDialog> createState() => _VerificationDialogState();
}

class _VerificationDialogState extends State<VerificationDialog> {
  VerificationState _state = const VerificationState(stage: 'requested');
  StreamSubscription<VerificationState>? _subscription;
  String? _error;
  bool _busy = false;
  @override
  void initState() {
    super.initState();
    _subscription = widget.session.watch().listen(
      (state) {
        if (mounted) setState(() => _state = state);
      },
      onError: (Object _) {
        if (mounted) {
          setState(
            () => _error = 'Verification disconnected. Cancel and try again.',
          );
        }
      },
    );
  }

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    if (_state.stage != 'done') {
      unawaited(widget.session.cancel().catchError((Object _) {}));
    }
    super.dispose();
  }

  Future<void> _act(
    Future<void> Function() action, {
    bool close = false,
  }) async {
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      if (mounted && close && route != null && route.isActive) {
        if (route.isCurrent) {
          navigator.pop();
        } else {
          navigator.removeRoute(route);
        }
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : 'Could not complete verification. Try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: BloatDialog(
      scrollable: true,
      title: Text(
        _state.stage == 'done' ? 'Device verified' : 'Verify this device',
      ),
      content: SizedBox(
        width: 490,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(switch (_state.stage) {
              'compare' => 'Compare these emoji and numbers with your other device. Confirm only if they match exactly.',
              'waiting' => 'Waiting for confirmation on your other device…',
              'done' => 'Both devices confirmed the same code. This device is now trusted.',
              'cancelled' => 'Verification was cancelled or expired. You can start a new request.',
              _ =>
                widget.incoming
                    ? 'Return to the other device and compare the verification code when it appears.'
                    : 'Open an existing trusted Matrix client and accept the verification request from Bloat.',
            }),
            if (_state.deviceId.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text('Other device: ${_state.deviceId}'),
              ),
            if (_state.stage == 'compare') ...[
              const SizedBox(height: 24),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 16,
                runSpacing: 16,
                children: [
                  for (var i = 0; i < _state.emoji.length; i++)
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _state.emoji[i],
                          style: const TextStyle(fontSize: 32),
                        ),
                        Text(
                          _state.labels[i],
                          style: const TextStyle(fontSize: 11),
                        ),
                      ],
                    ),
                ],
              ),
              const SizedBox(height: 24),
              BloatSelectableText(
                _state.decimals.join('   '),
                style: const TextStyle(fontSize: 24, fontFamily: 'monospace'),
              ),
            ],
            if (_state.stage == 'waiting' || _state.stage == 'requested')
              const Padding(
                padding: EdgeInsets.only(top: 24),
                child: BloatProgress(),
              ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Text(
                  _error!,
                  style: TextStyle(color: BloatTheme.of(context).colors.error),
                ),
              ),
          ],
        ),
      ),
      actions: [
        if (_state.stage == 'done' || _state.stage == 'cancelled')
          BloatButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          )
        else ...[
          BloatTextButton(
            onPressed: _busy
                ? null
                : () => _act(() => widget.session.cancel(), close: true),
            child: const Text('Cancel'),
          ),
          if (_state.stage == 'compare') ...[
            BloatTextButton(
              onPressed: _busy
                  ? null
                  : () => _act(
                      () => widget.session.cancel(mismatch: true),
                      close: true,
                    ),
              child: const Text('They don’t match'),
            ),
            BloatButton(
              onPressed: _busy
                  ? null
                  : () => _act(() async {
                      await widget.session.confirm();
                      if (mounted && _state.stage == 'compare') {
                        setState(
                          () => _state = VerificationState(
                            stage: 'waiting',
                            deviceId: _state.deviceId,
                          ),
                        );
                      }
                    }),
              child: const Text('They match'),
            ),
          ],
        ],
      ],
    ),
  );
}
