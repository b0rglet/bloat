import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';

import '../../app/glass_widgets.dart';
import '../../app/theme.dart';
import '../../core/account_backend.dart';
import '../../core/models.dart';

/// Make signing a new device discoverable. Trust still comes from the SDK.
class DeviceVerificationNotice extends StatefulWidget {
  const DeviceVerificationNotice({
    super.key,
    required this.account,
    required this.connection,
    required this.onManage,
  });
  final AccountBackend account;
  final ValueListenable<ConnectionStatus> connection;
  final Future<void> Function() onManage;
  @override
  State<DeviceVerificationNotice> createState() =>
      DeviceVerificationNoticeState();
}

class DeviceVerificationNoticeState extends State<DeviceVerificationNotice> {
  SecurityInfo? _security;
  Timer? _retry;
  int _generation = 0, _pollSeconds = 10;
  bool _failed = false, _managing = false;
  @override
  void initState() {
    super.initState();
    widget.connection.addListener(_connection);
    _connection();
  }

  void _connection() {
    if (widget.connection.value == ConnectionStatus.online) {
      _pollSeconds = 10;
      unawaited(refresh());
    } else {
      _retry?.cancel();
    }
  }

  Future<void> refresh() async {
    _retry?.cancel();
    final generation = ++_generation;
    try {
      final value = await widget.account.securityStatus();
      if (!mounted || generation != _generation) return;
      setState(() {
        _security = value;
        _failed = false;
      });
      if (!value.verified &&
          widget.connection.value == ConnectionStatus.online) {
        _retry = Timer(Duration(seconds: _pollSeconds), refresh);
        _pollSeconds = (_pollSeconds * 2).clamp(10, 300);
      }
    } catch (_) {
      if (!mounted || generation != _generation) return;
      setState(() => _failed = true);
      if (widget.connection.value == ConnectionStatus.online) {
        _retry = Timer(const Duration(seconds: 30), refresh);
      }
    }
  }

  @override
  void dispose() {
    _retry?.cancel();
    _generation++;
    widget.connection.removeListener(_connection);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_failed && (_security == null || _security!.verified)) {
      return const SizedBox.shrink();
    }
    final theme = BloatTheme.of(context);
    return Container(
      key: const ValueKey('device-verification-notice'),
      padding: const EdgeInsets.fromLTRB(12, 3, 8, 3),
      color: theme.colors.material,
      child: Row(
        children: [
          Icon(
            CupertinoIcons.shield,
            size: 14,
            color: theme.colors.secondaryText,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _failed ? 'Device verification status could not be checked.' : 'Set up recovery or verify this device before encrypted messages can be sent.',
              style: theme.text.small,
            ),
          ),
          const SizedBox(width: 8),
          BloatTextButton(
            onPressed: _managing
                ? null
                : () async {
                    setState(() => _managing = true);
                    try {
                      await widget.onManage();
                    } finally {
                      if (mounted) {
                        await refresh();
                        if (mounted) setState(() => _managing = false);
                      }
                    }
                  },
            child: Text(
              _failed ? 'Check device…' : 'Verify device…',
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}
