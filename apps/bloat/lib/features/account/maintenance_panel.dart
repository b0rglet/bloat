import 'dart:async';

import '../../app/native_widgets.dart';

import '../../app/glass_widgets.dart';
import '../../core/maintenance_backend.dart';
import '../../core/models.dart';
import '../media/attachment_view.dart' show clearAttachmentPreviews;

String _message(Object error) => error is ChatFailure
    ? error.message
    : 'Could not complete this action. Try again.';

class StoragePanel extends StatefulWidget {
  const StoragePanel({super.key, required this.backend});
  final MaintenanceBackend backend;
  @override
  State<StoragePanel> createState() => _StoragePanelState();
}

class _StoragePanelState extends State<StoragePanel> {
  MediaStorageInfo? _usage;
  String? _error;
  bool _busy = false;
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final usage = await widget.backend.mediaStorageUsage();
      if (mounted) setState(() => _usage = usage);
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    }
  }

  Future<void> _clear() async {
    final confirmed = await showBloatDialog<bool>(
      context: context,
      builder: (context) => BloatDialog(
        title: const Text('Clear downloaded media?'),
        content: const SizedBox(
          width: 380,
          child: Text(
            'Images and files can be downloaded again. Encryption keys, cached messages, drafts and pending uploads are kept.',
          ),
        ),
        actions: [
          BloatTextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          BloatButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Clear media'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final backend = widget.backend;
      final usage = await backend.clearDownloadedMedia();
      clearAttachmentPreviews(backend);
      PaintingBinding.instance.imageCache.clear();
      if (mounted) setState(() => _usage = usage);
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: BloatDialog(
      title: const Text('Storage'),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _usage == null
                  ? 'Reading media storage…'
                  : _usage!.known
                  ? 'Media storage: ${(_usage!.bytes / 1048576).toStringAsFixed(1)} MB'
                  : 'Media storage size is unavailable',
              key: const ValueKey('media-storage-size'),
            ),
            const SizedBox(height: 12),
            const Text(
              'Includes downloaded files, media metadata and protected pending uploads. Only downloaded media is removed.',
            ),
            const SizedBox(height: 16),
            BloatButton(
              onPressed: _busy || _usage == null ? null : _clear,
              child: const Text('Clear downloaded media…'),
            ),
            if (_busy)
              const Padding(
                padding: EdgeInsets.only(top: 16),
                child: BloatProgress(),
              ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  _error!,
                  style: TextStyle(color: BloatTheme.of(context).colors.error),
                ),
              ),
          ],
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

class DevicesPanel extends StatefulWidget {
  const DevicesPanel({super.key, required this.backend});
  final MaintenanceBackend backend;
  @override
  State<DevicesPanel> createState() => _DevicesPanelState();
}

class _DevicesPanelState extends State<DevicesPanel> {
  List<AccountDeviceInfo>? _devices;
  final _pageCursors = <String?>[null];
  int _page = 0, _total = 0;
  bool _loading = false;
  String? _error;
  int _refreshGeneration = 0;
  bool _busy = false, _waitingForInput = false;
  DeviceRemovalAttempt? _removalAttempt;
  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _removalAttempt?.dispose();
    _removalAttempt = null;
    super.dispose();
  }

  Future<void> _refresh({int page = 0}) async {
    final generation = ++_refreshGeneration;
    setState(() => _loading = true);
    try {
      final backend = widget.backend;
      final result = backend is PagedDevicesBackend
          ? await (backend as PagedDevicesBackend).accountDevicesPage(
              from: _pageCursors[page],
            )
          : null;
      final devices = result?.devices ?? await backend.accountDevices();
      if (mounted && generation == _refreshGeneration) {
        setState(() {
          _devices = devices;
          _total = result?.total ?? devices.length;
          _page = page;
          _pageCursors.removeRange(page + 1, _pageCursors.length);
          if (result?.nextCursor case final cursor?) _pageCursors.add(cursor);
          _error = null;
        });
      }
    } catch (error) {
      if (mounted && generation == _refreshGeneration) {
        setState(() => _error = _message(error));
      }
    } finally {
      if (mounted && generation == _refreshGeneration) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _remove(AccountDeviceInfo device) async {
    if (device.current || _busy) return;
    // Reserve the flow before confirmation so another click cannot start a
    // second prompt and overwrite the attempt owned by this panel.
    setState(() {
      // A list requested before removal cannot describe its result.
      _refreshGeneration++;
      _loading = false;
      _busy = true;
      _waitingForInput = true;
      _error = null;
    });
    DeviceRemovalAttempt? attempt;
    try {
      final confirmed = await showBloatDialog<bool>(
        context: context,
        builder: (context) => BloatDialog(
          title: const Text('Sign out this device?'),
          content: SizedBox(
            width: 400,
            child: Text(
              'The session on ${device.name.isEmpty ? device.id : device.name} will end. This Bloat session stays signed in.',
            ),
          ),
          actions: [
            BloatTextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            BloatButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Sign out device'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      setState(() => _waitingForInput = false);
      attempt = await widget.backend.beginDeviceRemoval(device.id);
      if (!mounted) return;
      _removalAttempt = attempt;
      if (attempt != null) {
        setState(() => _waitingForInput = true);
        final password = await showBloatDialog<String>(
          context: context,
          builder: (_) => const _DevicePasswordDialog(),
        );
        if (mounted) setState(() => _waitingForInput = false);
        if (password == null || !mounted) return;
        await attempt.submitPassword(password);
      }
      await _refresh();
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (identical(_removalAttempt, attempt)) _removalAttempt = null;
      attempt?.dispose();
      if (mounted) {
        setState(() {
          _busy = false;
          _waitingForInput = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: BloatDialog(
      title: const Text('Devices'),
      content: SizedBox(
        width: 570,
        height: 410,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Review the devices signed into your account. Sign out any device you don’t recognize.',
            ),
            const SizedBox(height: 12),
            Expanded(
              child: _devices == null
                  ? Center(
                      child: _error == null
                          ? const BloatActivityIndicator()
                          : const Text('Device list unavailable'),
                    )
                  : ListView.separated(
                      itemCount: _devices!.length,
                      separatorBuilder: (_, _) => const BloatDivider(height: 1),
                      itemBuilder: (context, index) {
                        final device = _devices![index];
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '${device.name.isEmpty ? 'Unnamed device' : device.name}${device.current ? ' · This device' : ''}',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    BloatSelectableText(
                                      device.id,
                                      style: BloatTheme.of(context).text.small,
                                    ),
                                    Text(
                                      '${switch (device.trust) {
                                        'verified' => 'Verified',
                                        'unverified' => 'Unverified',
                                        _ => 'Trust unknown',
                                      }}${device.lastSeen == null ? '' : ' · ${bloatDate(device.lastSeen!)}'}',
                                      style: BloatTheme.of(context).text.small,
                                    ),
                                    if (device.lastSeenIp != null)
                                      Text(
                                        device.lastSeenIp!,
                                        style: BloatTheme.of(context)
                                            .text
                                            .small,
                                      ),
                                  ],
                                ),
                              ),
                              if (!device.current)
                                BloatTextButton(
                                  key: ValueKey('remove-device-${device.id}'),
                                  onPressed: _busy
                                      ? null
                                      : () => _remove(device),
                                  child: const Text('Sign out…'),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
            if (_devices != null)
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '$_total devices${_pageCursors.length > 1 ? ' · page ${_page + 1}' : ''}',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  if (_page > 0)
                    BloatTextButton(
                      onPressed: _busy || _loading
                          ? null
                          : () => _refresh(page: _page - 1),
                      child: const Text('Previous'),
                    ),
                  if (_page + 1 < _pageCursors.length)
                    BloatTextButton(
                      onPressed: _busy || _loading
                          ? null
                          : () => _refresh(page: _page + 1),
                      child: const Text('Next'),
                    ),
                ],
              ),
            if (_loading) const BloatProgress(),
            if (_busy && !_waitingForInput) const BloatProgress(),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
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
      actions: [
        BloatTextButton(
          onPressed: _busy ? null : () => _refresh(),
          child: const Text('Refresh'),
        ),
        BloatTextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    ),
  );
}

class _DevicePasswordDialog extends StatefulWidget {
  const _DevicePasswordDialog();
  @override
  State<_DevicePasswordDialog> createState() => _DevicePasswordDialogState();
}

class _DevicePasswordDialogState extends State<_DevicePasswordDialog> {
  final _input = TextEditingController();
  @override
  void dispose() {
    _input.clear();
    _input.dispose();
    super.dispose();
  }

  void _submit() {
    if (_input.text.isNotEmpty) Navigator.pop(context, _input.text);
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: const Text('Confirm your password'),
    content: SizedBox(
      width: 380,
      child: BloatTextField(
        key: const ValueKey('device-removal-password'),
        controller: _input,
        autofocus: true,
        obscureText: true,
        autocorrect: false,
        enableSuggestions: false,
        placeholder: 'Account password',
        onSubmitted: (_) => _submit(),
      ),
    ),
    actions: [
      BloatTextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      BloatButton(onPressed: _submit, child: const Text('Sign out device')),
    ],
  );
}
