import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../app/settings_form.dart';
import '../../core/account_profile_backend.dart';
import '../../core/models.dart';
import '../../platform/desktop_services.dart';
import '../../platform/external_links.dart';

/// Profile errors are independent of device verification and notification status.
class ProfileSettings extends StatefulWidget {
  const ProfileSettings({
    super.key,
    required this.backend,
    required this.userId,
    required this.enabled,
    required this.onBusyChanged,
    this.desktop = const DesktopServices(),
    this.showIdentity = true,
  });
  final AccountProfileBackend backend;
  final String userId;
  final bool enabled;
  final ValueChanged<bool> onBusyChanged;
  final DesktopServices desktop;
  final bool showIdentity;

  @override
  State<ProfileSettings> createState() => _ProfileSettingsState();
}

class _ProfileSettingsState extends State<ProfileSettings> {
  final _name = TextEditingController(), _device = TextEditingController();
  AccountProfile? _profile;
  String? _error;
  String? _notice, _operation;
  bool _busy = false, _loading = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _name.addListener(_edited);
    _device.addListener(_edited);
    unawaited(_load());
  }

  void _edited() => setState(() => _notice = null);

  bool get _nameChanged => _name.text.trim() != _profile?.displayName;
  bool get _deviceChanged => _device.text.trim() != _profile?.deviceName;
  bool get _canEdit =>
      widget.enabled && !_busy && !_loading && _profile != null;

  String? _nameError(String value, {required bool device}) {
    final trimmed = value.trim();
    if (device && trimmed.isEmpty) return 'Enter a device name.';
    if (utf8.encode(trimmed).length > 255) return 'Use a shorter name.';
    if (RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(trimmed)) {
      return 'Use a name without control characters.';
    }
    return null;
  }

  bool get _canSaveName =>
      _canEdit && _nameChanged && _nameError(_name.text, device: false) == null;
  bool get _canSaveDevice =>
      _canEdit &&
      _deviceChanged &&
      _nameError(_device.text, device: true) == null;

  @override
  void didUpdateWidget(ProfileSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) {
      _profile = null;
      _name.clear();
      _device.clear();
      _error = null;
      _notice = null;
      _busy = false;
      unawaited(_load());
    }
  }

  String _message(Object error) => error is ChatFailure
      ? error.message
      : 'Could not update your profile. Check your connection and try again.';

  Future<void> _load({
    bool preserveEdits = false,
    bool refreshName = false,
    bool refreshDevice = false,
  }) async {
    final generation = ++_generation;
    final previous = _profile;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final value = await widget.backend.accountProfile();
      if (!mounted || generation != _generation) return;
      setState(() {
        _profile = value;
        if (!preserveEdits ||
            previous == null ||
            refreshName ||
            _name.text == previous.displayName) {
          _name.text = value.displayName;
        }
        if (!preserveEdits ||
            previous == null ||
            refreshDevice ||
            _device.text == previous.deviceName) {
          _device.text = value.deviceName;
        }
        _error = null;
      });
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() => _error = _message(error));
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _run(
    Future<bool> Function(AccountProfileBackend) action, {
    required String operation,
    String? success,
    bool reload = true,
    bool refreshName = false,
    bool refreshDevice = false,
  }) async {
    if (_busy || !widget.enabled) return;
    final owner = widget.backend;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
      _operation = operation;
    });
    widget.onBusyChanged(true);
    try {
      final changed = await action(owner);
      if (mounted && widget.backend == owner && changed) {
        if (reload) {
          await _load(
            preserveEdits: true,
            refreshName: refreshName,
            refreshDevice: refreshDevice,
          );
        }
        if (mounted && widget.backend == owner && _error == null) {
          setState(() => _notice = success);
        }
      }
    } catch (error) {
      if (mounted && widget.backend == owner) {
        setState(() => _error = _message(error));
      }
    } finally {
      if (mounted && widget.backend == owner) {
        setState(() => _busy = false);
        widget.onBusyChanged(false);
      }
    }
  }

  Future<void> _saveName() async {
    if (!_canSaveName) return;
    final value = _name.text.trim();
    await _run(
      (owner) async {
        await owner.setProfileName(value);
        return true;
      },
      operation: 'Saving display name…',
      success: 'Display name saved.',
      refreshName: true,
    );
  }

  Future<void> _saveDevice() async {
    if (!_canSaveDevice) return;
    final value = _device.text.trim();
    await _run(
      (owner) async {
        await owner.setDeviceName(value);
        return true;
      },
      operation: 'Renaming this device…',
      success: 'Device name saved.',
      refreshDevice: true,
    );
  }

  Future<void> _avatar() => _run(
    (owner) async {
      final files = await widget.desktop.pickAttachments(
        viewId: defaultTargetPlatform == TargetPlatform.macOS
            ? View.of(context).viewId
            : null,
      );
      try {
        if (!mounted ||
            files.isEmpty ||
            owner != widget.backend ||
            !widget.enabled) {
          return false;
        }
        if (files.length != 1 ||
            files.single.size == 0 ||
            files.single.size > 4 * 1024 * 1024 ||
            !const {
              'image/png',
              'image/jpeg',
              'image/webp',
            }.contains(files.single.mime)) {
          throw const ChatFailure(
            'Choose one PNG, JPEG or WebP image no larger than 4 MiB.',
          );
        }
        final file = files.single;
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in file.openRead()) {
          bytes.add(chunk);
        }
        if (!mounted || owner != widget.backend || !widget.enabled) {
          return false;
        }
        await owner.setProfileAvatar(file.mime, bytes.takeBytes());
        return true;
      } finally {
        await Future.wait(files.map((file) => file.close()));
      }
    },
    operation: 'Updating profile image…',
    success: 'Profile image updated.',
  );

  Future<void> _removeAvatar() => _run(
    (owner) async {
      await owner.setProfileAvatar('', Uint8List(0));
      return true;
    },
    operation: 'Removing profile image…',
    success: 'Profile image removed.',
  );

  Future<void> _manage() => _run(
    (owner) async {
      final url = await owner.accountManagementUrl();
      if (!mounted || owner != widget.backend) return false;
      if (url == null) {
        throw const ChatFailure(
          'Your account provider does not advertise an account settings page.',
        );
      }
      await openExternalWebLink(context, url);
      return true;
    },
    operation: 'Opening account settings…',
    reload: false,
  );

  @override
  Widget build(BuildContext context) {
    final canEdit = _canEdit;
    final theme = BloatTheme.of(context);
    return BloatSettingsGroup(
      title: 'Profile',
      footer: const Text(
        'Your display name and profile image are public Matrix profile information.',
      ),
      children: [
        if (widget.showIdentity) BloatSelectableText(widget.userId),
        if (_loading && !_busy) const Text('Loading profile…'),
        if (_profile != null) ...[
          BloatSettingsRow(
            label: 'Display name',
            subtitle: const Text('Leave blank to use your Matrix ID.'),
            controlWidth: 400,
            control: _ProfileFieldAction(
              field: BloatTextField(
                label: 'Display name',
                showLabel: false,
                key: const ValueKey('profile-display-name'),
                controller: _name,
                enabled: canEdit,
                error: _nameChanged
                    ? _nameError(_name.text, device: false)
                    : null,
                maxLength: 255,
                onSubmitted: (_) => _saveName(),
              ),
              action: BloatSecondaryButton(
                onPressed: _canSaveName ? _saveName : null,
                child: const Text('Save display name'),
              ),
            ),
          ),
          BloatSettingsRow(
            label: 'This device’s name',
            controlWidth: 400,
            control: _ProfileFieldAction(
              field: BloatTextField(
                label: 'This device’s name',
                showLabel: false,
                key: const ValueKey('profile-device-name'),
                controller: _device,
                enabled: canEdit,
                error: _deviceChanged
                    ? _nameError(_device.text, device: true)
                    : null,
                maxLength: 255,
                onSubmitted: (_) => _saveDevice(),
              ),
              action: BloatSecondaryButton(
                onPressed: _canSaveDevice ? _saveDevice : null,
                child: const Text('Rename this device'),
              ),
            ),
          ),
          BloatSettingsRow(
            label: 'Profile image',
            subtitle: Text(
              _profile!.hasAvatar ? 'An image is set.' : 'No image is set.',
            ),
            controlWidth: 400,
            control: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (widget.desktop.filesAvailable)
                  BloatSecondaryButton(
                    onPressed: canEdit ? _avatar : null,
                    child: const Text('Choose profile image'),
                  ),
                if (_profile!.hasAvatar)
                  BloatTextButton(
                    onPressed: canEdit ? _removeAvatar : null,
                    child: const Text('Remove profile image'),
                  ),
              ],
            ),
          ),
          if (_profile!.managedAccount)
            BloatSecondaryButton(
              onPressed: canEdit ? _manage : null,
              child: const Text('Manage account in browser'),
            )
          else
            Text(
              'Password changes, email settings and account deletion are managed by your homeserver. Signing out of Bloat does not delete your Matrix account.',
              style: theme.text.small,
            ),
        ],
        if (_error != null) ...[
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_error!, style: TextStyle(color: theme.colors.error)),
              const SizedBox(height: 8),
              BloatTextButton(
                onPressed: widget.enabled && !_busy && !_loading
                    ? () => _load(preserveEdits: true)
                    : null,
                child: const Text('Retry profile'),
              ),
            ],
          ),
        ],
        if (_busy || _notice != null)
          Semantics(
            liveRegion: true,
            child: Text(
              _busy ? _operation! : _notice!,
              style: theme.text.small,
            ),
          ),
      ],
    );
  }

  @override
  void dispose() {
    _generation++;
    _name.removeListener(_edited);
    _device.removeListener(_edited);
    _name.dispose();
    _device.dispose();
    super.dispose();
  }
}

/// Keeps the edited value beside its action on desktop, and stacks naturally
/// when a narrow window or enlarged text needs the full available field width.
class _ProfileFieldAction extends StatelessWidget {
  const _ProfileFieldAction({required this.field, required this.action});
  final Widget field, action;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
      final stacked = constraints.maxWidth < 340 * scale;
      // Keep the field's element (and its focus/selection) when resizing across
      // the breakpoint; changing Row to Column would recreate that subtree.
      return Flex(
        direction: stacked ? Axis.vertical : Axis.horizontal,
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Flexible(fit: FlexFit.loose, child: field),
          SizedBox(width: stacked ? 0 : 8, height: stacked ? 8 : 0),
          Align(alignment: Alignment.centerRight, child: action),
        ],
      );
    },
  );
}
