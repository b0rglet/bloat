import '../../app/glass_widgets.dart';

import 'dart:async';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;

import '../../app/native_widgets.dart';
import '../../app/settings_form.dart';

import '../../core/account_backend.dart';
import '../../core/account_profile_backend.dart';
import '../../core/maintenance_backend.dart';
import 'maintenance_panel.dart';
import 'profile_settings.dart';
import 'notification_rules.dart';
import '../rooms/conversation_tools_dialog.dart';
import '../../core/conversation_tools_backend.dart';
import '../../core/chat_backend.dart';
import '../../core/chat_controller.dart';
import '../../core/models.dart';
import '../../core/notification_coordinator.dart';
import '../../core/mobile_push.dart';
import '../../app/mobile_push_tile.dart';
import '../../platform/mobile_platform.dart';

class _AccountSecretDialog extends StatefulWidget {
  const _AccountSecretDialog({
    required this.title,
    required this.description,
    required this.label,
    required this.action,
    this.allowWhitespace = false,
  });

  final String title, description, label, action;
  final bool allowWhitespace;

  @override
  State<_AccountSecretDialog> createState() => _AccountSecretDialogState();
}

class _AccountSecretDialogState extends State<_AccountSecretDialog> {
  final _password = TextEditingController();

  bool get _canSubmit => widget.allowWhitespace
      ? _password.text.isNotEmpty
      : _password.text.trim().isNotEmpty;

  void _submit() {
    if (_canSubmit) Navigator.pop(context, _password.text);
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: Text(widget.title),
    scrollable: true,
    content: SizedBox(
      width: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(widget.description),
          const SizedBox(height: 16),
          BloatTextField(
            controller: _password,
            label: widget.label,
            obscureText: true,
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            maxLength: 4096,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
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
        onPressed: _canSubmit ? _submit : null,
        child: Text(widget.action),
      ),
    ],
  );

  @override
  void dispose() {
    _password.clear();
    _password.dispose();
    super.dispose();
  }
}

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
  bool _busy = false;

  @override
  void didUpdateWidget(AccountPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) _busy = false;
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: BloatDialog(
      title: const Text('Account settings'),
      content: SizedBox(
        width: 540,
        child: SingleChildScrollView(
          child: AccountContent(
            key: ObjectKey(widget.backend),
            backend: widget.backend,
            controller: widget.controller,
            notifications: widget.notifications,
            onBusyChanged: (busy) => setState(() => _busy = busy),
          ),
        ),
      ),
      actions: [
        BloatTextButton(
          onPressed: _busy
              ? null
              : () {
                  if (!_busy) Navigator.pop(context);
                },
          child: const Text('Done'),
        ),
      ],
    ),
  );
}

/// Account controls shared by the standalone and application settings panes.
/// The host prevents navigation and dismissal while [onBusyChanged] is true.
class AccountContent extends StatefulWidget {
  const AccountContent({
    super.key,
    required this.backend,
    this.notifications,
    this.mobilePush,
    this.controller,
    this.onBusyChanged,
  });
  final ChatBackend backend;
  final ChatController? controller;
  final NotificationCoordinator? notifications;
  final MobilePushAccount? mobilePush;
  final ValueChanged<bool>? onBusyChanged;

  @override
  State<AccountContent> createState() => _AccountContentState();
}

class _AccountContentState extends State<AccountContent> {
  SecurityInfo? _security;
  bool _busy = false;
  bool _showProfile = false;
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
    final owner = account;
    final notifications = widget.notifications;
    try {
      final value = await owner?.securityStatus();
      if (!mounted) return;
      setState(() => _security = value);
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = _message(error));
    }
    try {
      await notifications?.refresh();
    } catch (error) {
      if (mounted) setState(() => _error ??= _message(error));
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
    widget.onBusyChanged?.call(true);
    try {
      await action();
      if (mounted) await _refresh();
    } catch (error) {
      if (mounted) {
        setState(() => _error = failureMessage ?? _message(error));
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        widget.onBusyChanged?.call(false);
      }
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
      builder: (_) => VerificationDialog(
        session: session,
        localAccountId: widget.backend.userId,
      ),
    );
  });
  Future<void> _recover() => _run(() async {
    final key = await showBloatDialog<String>(
      context: context,
      builder: (_) => const _AccountSecretDialog(
        title: 'Restore encryption keys',
        description: 'Enter your existing Matrix recovery key or recovery passphrase. This restores your identity and access to backed-up messages.',
        label: 'Recovery key or passphrase',
        action: 'Restore keys',
      ),
    );
    if (key != null && mounted) await account!.recoverKeys(key);
  });

  Future<void> _initializeEncryption() => _run(() async {
    final setup = widget.backend as EncryptionSetupBackend;
    var complete = await setup.initializeEncryption();
    if (!mounted) return;
    if (!complete) {
      final password = await showBloatDialog<String>(
        context: context,
        builder: (_) => const _AccountSecretDialog(
          title: 'Confirm encryption setup',
          description: 'Your homeserver requires your account password to create its encryption identity. Bloat will not save this password.',
          label: 'Account password',
          action: 'Set up encryption',
          allowWhitespace: true,
        ),
      );
      if (password == null || !mounted) return;
      complete = await setup.initializeEncryption(password: password);
    }
    if (!complete) {
      throw const ChatFailure(
        'The server still requires account authentication. Try setup again.',
      );
    }
    final status = await account!.securityStatus();
    if (!mounted) return;
    if (status.recovery == 'disabled') {
      final key = await account!.enableRecovery();
      if (mounted) await _showRecoveryKey(key);
    }
  });

  Future<void> _enableRecovery() => _run(() async {
    final key = await account!.enableRecovery();
    if (mounted) await _showRecoveryKey(key);
  });

  Future<void> _rotateRecovery() => _run(() async {
    final confirmed = await showBloatDialog<bool>(
      context: context,
      builder: (context) => BloatDialog(
        title: const Text('Change recovery key?'),
        scrollable: true,
        content: const SizedBox(
          width: 440,
          child: Text(
            'This replaces the key used to restore your account. Your message backup and verified identity are kept. Save the new key before closing this window.',
          ),
        ),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          BloatButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Change key'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final key = await (widget.backend as EncryptionSetupBackend)
        .rotateRecoveryKey();
    if (mounted) await _showRecoveryKey(key);
  });

  Future<void> _showRecoveryKey(String key) async {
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
            scrollable: true,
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
                    style: TextStyle(
                      fontFamily: bloatMonospaceFamily,
                      fontFamilyFallback: bloatMonospaceFallback,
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
  }

  @override
  Widget build(BuildContext context) {
    final notifications = widget.notifications;
    final security = _security;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        BloatSettingsGroup(
          title: 'Account',
          children: [
            BloatSelectableText(widget.backend.userId),
            if (widget.backend is AccountProfileBackend ||
                widget.backend is MaintenanceBackend)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (widget.backend is AccountProfileBackend)
                    BloatSecondaryButton(
                      onPressed: _busy
                          ? null
                          : () => setState(() => _showProfile = !_showProfile),
                      child: Text(
                        _showProfile
                            ? 'Hide profile and account'
                            : 'Profile and account…',
                      ),
                    ),
                  if (widget.backend is MaintenanceBackend) ...[
                    BloatSecondaryButton(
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
                    BloatSecondaryButton(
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
                ],
              ),
          ],
        ),
        if (widget.backend is AccountProfileBackend && _showProfile)
          ProfileSettings(
            backend: widget.backend as AccountProfileBackend,
            userId: widget.backend.userId,
            showIdentity: false,
            enabled: !_busy,
            onBusyChanged: (busy) {
              setState(() => _busy = busy);
              widget.onBusyChanged?.call(busy);
            },
          ),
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
                        Text(
                          offer.userId == widget.backend.userId
                              ? 'Verify another device'
                              : 'Verification request',
                        ),
                        BloatSelectableText(
                          'From: ${offer.userId}\nYour account: ${widget.backend.userId}\nDevice: ${offer.deviceId}',
                        ),
                        Text(
                          offer.userId == widget.backend.userId
                              ? 'Accept only if you started verification on your other device.'
                              : 'Accept only if you expect this request. Compare the code with this person over a trusted channel.',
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
                                      final localAccountId =
                                          widget.backend.userId;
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
                                        builder: (_) => VerificationDialog(
                                          session: session,
                                          incoming: true,
                                          localAccountId: localAccountId,
                                          otherUserId:
                                              offer.userId == localAccountId
                                              ? null
                                              : offer.userId,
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
          BloatSettingsGroup(
            title: 'Privacy',
            children: [
              ValueListenableBuilder<bool>(
                valueListenable: widget.controller!.shareReadReceipts,
                builder: (_, value, _) => BloatSwitchTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Share read receipts'),
                  subtitle: const Text(
                    'Let other people see what you have read. Private read progress works with this turned off.',
                  ),
                  value: value,
                  onChanged: widget.controller!.setPublicReadReceipts,
                ),
              ),
              ValueListenableBuilder<bool>(
                valueListenable: widget.controller!.sharePresence,
                builder: (_, value, _) => BloatSwitchTile(
                  key: const ValueKey('share-presence'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Share online status'),
                  subtitle: const Text(
                    'Let people who share a room with you see when you are '
                    'online and when you were last active, while Bloat is '
                    'open. Turned off, Bloat tells your server you are '
                    'offline.',
                  ),
                  value: value,
                  onChanged: widget.controller!.setSharePresence,
                ),
              ),
            ],
          ),
        BloatSettingsGroup(
          title: 'Encryption',
          footer: widget.backend.isPreview
              ? null
              : const Text(
                  'Encrypted messages are shared only with devices signed by their owner’s identity. People without a published identity, or using unsigned devices, may not receive keys. Verify devices in a trusted client; Bloat does not automatically weaken this policy.',
                ),
          children: [
            if (account == null)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Text(
                  'Account security is available when signed in to Matrix.',
                ),
              )
            else ...[
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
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
                          : !security.hasIdentity
                          ? 'Set up account encryption'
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
                        security.hasIdentity
                            ? 'This login has not been verified. Verify it from a trusted Matrix client, or restore your existing recovery key to sign this device.'
                            : 'Set up an encryption identity and recovery key for this account. If you already have a recovery key, restore it instead.',
                        style: BloatTheme.of(context).text.small,
                      ),
                    ),
                  if ((security?.hasIdentity == false ||
                          security?.canInitialize == true) &&
                      widget.backend is EncryptionSetupBackend)
                    BloatButton.icon(
                      onPressed: _busy ? null : _initializeEncryption,
                      icon: const Icon(CupertinoIcons.shield, size: 18),
                      label: Text(
                        security?.hasIdentity == true
                            ? 'Finish encryption setup'
                            : 'Set up encryption',
                      ),
                    ),
                  if (security?.verified != true &&
                      security?.hasIdentity != false)
                    BloatSecondaryButton.icon(
                      onPressed: _busy ? null : _verify,
                      icon: const Icon(
                        CupertinoIcons.desktopcomputer,
                        size: 18,
                      ),
                      label: const Text('Verify with another device'),
                    ),
                ],
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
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
                      if (security?.recovery == 'enabled' &&
                          security?.verified == true &&
                          widget.backend is EncryptionSetupBackend)
                        BloatSecondaryButton(
                          onPressed: _busy ? null : _rotateRecovery,
                          child: const Text('Change recovery key'),
                        ),
                    ],
                  ),
                ],
              ),
            ],
          ],
        ),
        if (widget.backend is ConversationToolsBackend &&
            widget.controller != null)
          BloatSettingsGroup(
            title: 'Conversation preferences',
            children: [
              BloatTextButton(
                onPressed: _busy
                    ? null
                    : () => conversationToolDialog<void>(
                        context,
                        widget.controller!,
                        (_) => NotificationRulesDialog(
                          backend: widget.backend as ConversationToolsBackend,
                        ),
                      ),
                child: const Text('Account notification rules…'),
              ),
              ValueListenableBuilder(
                valueListenable: widget.controller!.typingPreferences,
                builder: (context, prefs, _) => Column(
                  children: [
                    BloatSwitchTile(
                      dense: true,
                      title: const Text('Share my typing status'),
                      value: prefs.send,
                      onChanged: _busy
                          ? null
                          : (v) => widget.controller!.setTypingPreferences(
                              send: v,
                            ),
                    ),
                    BloatSwitchTile(
                      dense: true,
                      title: const Text('Show who is typing'),
                      value: prefs.show,
                      onChanged: _busy
                          ? null
                          : (v) => widget.controller!.setTypingPreferences(
                              show: v,
                            ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        if (mobilePlatform) ...[
          if (widget.mobilePush case final push?)
            BloatSettingsGroup(
              title: 'Notifications',
              children: [MobilePushTile(push: push)],
            ),
        ] else if (notifications == null || account == null)
          BloatSettingsGroup(
            title: 'Desktop notifications',
            children: [
              Text(
                widget.backend is NotificationBackend
                    ? 'Connecting to desktop notifications…'
                    : 'Notifications are available when signed in.',
              ),
            ],
          )
        else
          ValueListenableBuilder(
            valueListenable: notifications.status,
            builder: (context, status, _) {
              final prefs = status.preferences;
              final linux = defaultTargetPlatform == TargetPlatform.linux;
              final openSettings = BloatTextButton(
                onPressed: _busy
                    ? null
                    : () => _run(
                        () => notifications.desktop.invoke<void>(
                          'notificationSettings',
                        ),
                        failureMessage: 'Could not open notification settings. Open your system notification settings manually.',
                      ),
                child: const Text('Open notification settings'),
              );
              final needsPermission = status.permission == 'notDetermined';
              final alertsOff =
                  defaultTargetPlatform == TargetPlatform.macOS &&
                  status.authorized &&
                  !status.alerts;
              return BloatSettingsGroup(
                title: 'Desktop notifications',
                footer: const Text(
                  'Matrix mute and notification rules apply. The conversation you are reading stays quiet. Your system controls alert delivery.\n\nMinimize Bloat to keep syncing in the background. Notifications stop when you quit the app.',
                ),
                children: [
                  BloatSwitchTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Enable notifications'),
                    subtitle: needsPermission && !prefs.enabled
                        ? const Text(
                            'Turn on to request notification permission on this device.',
                          )
                        : null,
                    value: prefs.enabled,
                    onChanged: _busy
                        ? null
                        : (value) => _run(
                            () => notifications.preferences(
                              prefs.copyWith(enabled: value),
                              requestPermission:
                                  value &&
                                  (needsPermission ||
                                      defaultTargetPlatform ==
                                          TargetPlatform.macOS),
                            ),
                          ),
                  ),
                  if (prefs.enabled && needsPermission) ...[
                    const Text(
                      'Bloat needs permission to show notifications on this device.',
                    ),
                    BloatTextButton(
                      onPressed: _busy
                          ? null
                          : () => _run(
                              notifications.requestPermission,
                              failureMessage: 'Could not request notification permission. Try again.',
                            ),
                      child: const Text('Request notification permission'),
                    ),
                  ] else if (prefs.enabled &&
                      (!status.canAttemptDelivery || alertsOff)) ...[
                    Text(
                      alertsOff
                          ? 'Notification alerts are turned off in macOS. Choose a notification style for Bloat in System Settings.'
                          : status.permission == 'unsupported' ||
                                status.permission == 'unavailable'
                          ? 'Desktop notifications are unavailable in this session.'
                          : 'Notifications are blocked by your system. Allow Bloat in notification settings.',
                    ),
                    // Linux reports only a missing notification service here;
                    // desktop settings cannot provide one.
                    if (!linux) openSettings,
                  ] else if (linux && prefs.enabled) ...[
                    const Text(
                      'Your desktop controls banners, the lock screen and Do Not Disturb.',
                    ),
                    openSettings,
                  ],
                  BloatSwitchTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Show names and message previews'),
                    subtitle: const Text(
                      'Names and message content are hidden unless enabled',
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
                    dense: true,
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
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Unread count on app icon'),
                    subtitle: linux
                        ? const Text(
                            'Shown by docks and task bars that support unread counts',
                          )
                        : null,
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
                    dense: true,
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
                style: TextStyle(color: BloatTheme.of(context).colors.error),
              ),
            ),
          ),
      ],
    );
  }
}

class VerificationDialog extends StatefulWidget {
  const VerificationDialog({
    super.key,
    required this.session,
    this.incoming = false,
    this.localAccountId,
    this.otherUserId,
  });
  final VerificationSession session;
  final bool incoming;
  final String? localAccountId, otherUserId;
  @override
  State<VerificationDialog> createState() => _VerificationDialogState();
}

class _VerificationDialogState extends State<VerificationDialog> {
  VerificationState _state = const VerificationState(stage: 'requested');
  StreamSubscription<VerificationState>? _subscription;
  String? _error;
  bool _busy = false;
  bool _cancellationStarted = false;
  bool _streamFailed = false;
  @override
  void initState() {
    super.initState();
    _subscription = widget.session.watch().listen(
      (state) {
        if (mounted && !_streamFailed) setState(() => _state = state);
      },
      onError: (Object error) {
        if (mounted) {
          setState(() {
            _streamFailed = true;
            _error = error is ChatFailure
                ? error.message
                : 'Verification disconnected. Cancel and try again.';
          });
        }
      },
    );
  }

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    if (_state.stage != 'done' && !_cancellationStarted) {
      unawaited(
        Future<void>.sync(() => widget.session.cancel())
            .catchError((Object _) {}),
      );
    }
    super.dispose();
  }

  void _cancel({bool mismatch = false}) {
    if (!mounted || _busy) return;
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    setState(() {
      _busy = true;
      _cancellationStarted = true;
    });
    // Ending this local flow never waits for the other device or homeserver.
    // The SDK owns cancellation; a failed delivery does not verify the device.
    unawaited(
      Future<void>.sync(() => widget.session.cancel(mismatch: mismatch))
          .catchError((Object _) {}),
    );
    if (route != null && route.isActive) {
      if (route.isCurrent) {
        navigator.pop();
      } else {
        navigator.removeRoute(route);
      }
    }
  }

  Future<void> _act(Future<void> Function() action) async {
    if (!mounted || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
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
        widget.otherUserId != null
            ? (_state.stage == 'done'
                  ? 'Verification completed'
                  : 'Verify user')
            : (_state.stage == 'done'
                  ? 'Device verified'
                  : 'Verify this device'),
      ),
      content: SizedBox(
        width: 490,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.localAccountId case final localAccountId?) ...[
              BloatSelectableText('Your account: $localAccountId'),
              const SizedBox(height: 8),
            ],
            if (widget.otherUserId case final otherUserId?) ...[
              BloatSelectableText('Verify: $otherUserId'),
              const SizedBox(height: 12),
            ],
            Text(switch (_state.stage) {
              'compare' =>
                widget.otherUserId != null
                    ? 'Compare these emoji and numbers with this person over a trusted channel, such as in person or a call. Confirm only if they match exactly.'
                    : 'Compare these emoji and numbers with your other device. Confirm only if they match exactly.',
              'waiting' =>
                widget.otherUserId != null
                    ? 'Waiting for verification to finish…'
                    : 'Waiting for confirmation on your other device…',
              'done' =>
                widget.otherUserId != null
                    ? 'Both sides confirmed the same code. Message warnings may still need additional trusted key information.'
                    : 'Both devices confirmed the same code. This device is now trusted.',
              'cancelled' => 'Verification was cancelled or expired. You can start a new request.',
              _ =>
                widget.otherUserId != null
                    ? (widget.incoming
                          ? 'The request is accepted. Compare the code with this person when it appears.'
                          : 'Ask this person to accept the verification request in their Matrix client.')
                    : widget.incoming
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
                style: TextStyle(
                  fontSize: 24,
                  fontFamily: bloatMonospaceFamily,
                  fontFamilyFallback: bloatMonospaceFallback,
                ),
              ),
            ],
            if (!_streamFailed &&
                (_state.stage == 'waiting' || _state.stage == 'requested'))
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
            onPressed: _busy ? null : _cancel,
            child: const Text('Cancel'),
          ),
          if (_state.stage == 'compare' && !_streamFailed) ...[
            BloatTextButton(
              onPressed: _busy ? null : () => _cancel(mismatch: true),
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
