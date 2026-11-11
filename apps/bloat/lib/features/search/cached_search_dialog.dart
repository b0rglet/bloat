import 'dart:async';

import '../../app/native_widgets.dart';

import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/message_warning_icon.dart';
import '../../app/symbols.dart';
import '../../core/chat_controller.dart';
import '../../core/chat_backend.dart';
import '../account/user_verification.dart';
import '../../core/account_navigation.dart';
import '../../core/maintenance_backend.dart';
import '../../core/models.dart';

Future<void> showCachedSearch(
  BuildContext context,
  ChatController controller, {
  AccountNavigation? navigation,
}) async {
  final backend = controller.backend;
  if (backend is! CachedSearchBackend) return;
  final reveal = controller.obscureConversation();
  Object? result;
  try {
    result = await showBloatDialog<Object>(
      context: context,
      builder: (_) => CachedSearchDialog(
        backend: backend as CachedSearchBackend,
        controller: controller,
        room: controller.timeline.value.room,
        navigation: navigation,
        accountId: navigation?.accounts
            .where((account) => identical(account.controller, controller))
            .firstOrNull
            ?.id,
      ),
    );
  } finally {
    reveal();
  }
  if (result == null) return;
  if (result case (String accountId, CachedMessageMatch match)) {
    try {
      await navigation!.openRoom((
        accountId: accountId,
        roomId: match.roomId,
      ), eventId: match.eventId);
    } catch (error) {
      if (context.mounted) {
        showBloatNotice(
          context,
          error is ChatFailure
              ? error.message
              : 'Could not open this search result.',
        );
      }
    }
    return;
  }
  final match = result as CachedMessageMatch;
  final rooms = controller.rooms.value.where((room) => room.id == match.roomId);
  if (rooms.isNotEmpty) {
    await controller.navigateToCachedEvent(rooms.first, match.eventId);
  }
}

class CachedSearchDialog extends StatefulWidget {
  const CachedSearchDialog({
    super.key,
    required this.backend,
    this.room,
    this.navigation,
    this.accountId,
    this.controller,
  });
  final CachedSearchBackend backend;
  final ChatRoom? room;
  final AccountNavigation? navigation;
  final String? accountId;
  final ChatController? controller;
  @override
  State<CachedSearchDialog> createState() => _CachedSearchDialogState();
}

class _CachedSearchDialogState extends State<CachedSearchDialog> {
  final _input = TextEditingController();
  Timer? _debounce;
  StreamSubscription<CachedSearchSnapshot>? _subscription;
  CachedSearchSnapshot? _snapshot;
  String? _error;
  bool _allRooms = false, _searching = false;
  int _generation = 0;
  bool _allAccounts = false;
  final _accountSubscriptions = <StreamSubscription<CachedSearchSnapshot>>[];
  final _accountSnapshots = <String, CachedSearchSnapshot>{};
  final _accountErrors = <String, String>{};
  final _pendingAccounts = <String>{};
  final _resultAccounts = <String>[];
  late String? _accountId = widget.accountId;
  ChatRoom? get _room => _accountId == widget.accountId ? widget.room : null;
  CachedSearchBackend? get _backend {
    if (widget.navigation == null) return widget.backend;
    final backend = widget.navigation!.account(_accountId)?.controller?.backend;
    return backend is CachedSearchBackend
        ? backend as CachedSearchBackend
        : null;
  }

  @override
  void initState() {
    super.initState();
    _allRooms = _room == null;
  }

  @override
  void dispose() {
    _generation++;
    _debounce?.cancel();
    unawaited(_subscription?.cancel());
    for (final subscription in _accountSubscriptions) {
      unawaited(subscription.cancel());
    }
    _input.dispose();
    super.dispose();
  }

  void _changed(String _) {
    _debounce?.cancel();
    unawaited(_subscription?.cancel());
    _subscription = null;
    for (final subscription in _accountSubscriptions) {
      unawaited(subscription.cancel());
    }
    _accountSubscriptions.clear();
    _accountSnapshots.clear();
    _accountErrors.clear();
    _pendingAccounts.clear();
    _resultAccounts.clear();
    final generation = ++_generation;
    setState(() {
      _snapshot = null;
      _error = null;
      _searching = _input.text.trim().runes.length >= 2;
    });
    if (!_searching) return;
    if (_allAccounts) {
      final query = _input.text.trim();
      _debounce = Timer(
        const Duration(milliseconds: 250),
        () => _searchAccounts(query, generation),
      );
      return;
    }
    final backend = _backend;
    if (backend == null) {
      setState(() {
        _searching = false;
        _error = 'This account is not available for search.';
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 250), () {
      _subscription = backend
          .searchCachedMessages(
            _input.text.trim(),
            roomId: _allRooms ? null : _room?.id,
          )
          .listen(
            (snapshot) {
              if (mounted && generation == _generation) {
                setState(() {
                  _snapshot = snapshot;
                  _searching = false;
                });
              }
            },
            onError: (Object error) {
              if (mounted && generation == _generation) {
                setState(() {
                  _searching = false;
                  _snapshot = null;
                  _error = error is ChatFailure
                      ? error.message
                      : 'Could not search cached messages. Try again.';
                });
              }
            },
          );
    });
  }

  void _searchAccounts(String query, int generation) {
    final accounts = widget.navigation!.accounts.toList();
    _pendingAccounts.addAll(accounts.map((account) => account.id));
    for (final account in accounts) {
      final backend = account.controller?.backend;
      if (backend is! CachedSearchBackend) {
        _pendingAccounts.remove(account.id);
        _accountErrors[account.id] = '${account.userId}: account unavailable';
        continue;
      }
      void failed(Object error) {
        if (!mounted || generation != _generation) return;
        _pendingAccounts.remove(account.id);
        _accountErrors[account.id] =
            '${account.userId}: ${error is ChatFailure ? error.message : 'search unavailable'}';
        _publishAccounts(generation);
      }

      try {
        _accountSubscriptions.add(
          (backend as CachedSearchBackend)
              .searchCachedMessages(query)
              .listen(
                (snapshot) {
                  if (!mounted || generation != _generation) return;
                  _pendingAccounts.remove(account.id);
                  _accountErrors.remove(account.id);
                  _accountSnapshots[account.id] = snapshot;
                  _publishAccounts(generation);
                },
                onError: failed,
                onDone: () {
                  if (!mounted || generation != _generation) return;
                  _pendingAccounts.remove(account.id);
                  _publishAccounts(generation);
                },
              ),
        );
      } catch (error) {
        failed(error);
      }
    }
    _publishAccounts(generation);
  }

  void _publishAccounts(int generation) {
    if (!mounted || generation != _generation) return;
    final hits =
        <(String, CachedMessageMatch)>[
          for (final entry in _accountSnapshots.entries)
            for (final match in entry.value.results) (entry.key, match),
        ]..sort((a, b) {
          final byTime = b.$2.timestamp.compareTo(a.$2.timestamp);
          if (byTime != 0) return byTime;
          final byAccount = a.$1.compareTo(b.$1);
          return byAccount != 0
              ? byAccount
              : a.$2.eventId.compareTo(b.$2.eventId);
        });
    _resultAccounts
      ..clear()
      ..addAll(hits.map((hit) => hit.$1));
    setState(() {
      _searching = _pendingAccounts.isNotEmpty;
      _error = _accountErrors.isEmpty ? null : _accountErrors.values.join('\n');
      _snapshot = CachedSearchSnapshot(
        results: hits.map((hit) => hit.$2).toList(),
        scannedEvents: _accountSnapshots.values.fold(
          0,
          (sum, value) => sum + value.scannedEvents,
        ),
        scannedRooms: _accountSnapshots.values.fold(
          0,
          (sum, value) => sum + value.scannedRooms,
        ),
        complete:
            !_searching &&
            _accountSnapshots.values.every((value) => value.complete),
        limited: _accountSnapshots.values.any((value) => value.limited),
      );
    });
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: const Text('Search messages'),
    content: SizedBox(
      width: 620,
      height: 470,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BloatTextField(
            key: const ValueKey('cached-search-query'),
            controller: _input,
            autofocus: true,
            maxLength: 256,
            padding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            placeholder: 'Search cached messages…',
            leading: BloatSymbolIcon(BloatSymbol.search, size: 16),
            onChanged: _changed,
          ),
          const SizedBox(height: 10),
          if (widget.navigation?.multiple == true) ...[
            BloatMenuButton<String>(
              key: const ValueKey('search-account'),
              tooltip: 'Search account',
              icon: Text(
                _allAccounts
                    ? 'All accounts'
                    : widget.navigation!.account(_accountId)?.userId ??
                          'Choose account',
              ),
              itemBuilder: (_) => [
                const BloatMenuItem(value: '', child: Text('All accounts')),
                for (final account in widget.navigation!.accounts)
                  BloatMenuItem(
                    value: account.id,
                    enabled: account.controller?.backend is CachedSearchBackend,
                    child: Text(account.userId),
                  ),
              ],
              onSelected: (id) {
                setState(() {
                  _allAccounts = id.isEmpty;
                  if (id.isNotEmpty) _accountId = id;
                  _allRooms = true;
                });
                _changed(_input.text);
              },
            ),
            const SizedBox(height: 10),
          ],
          if (!_allAccounts && _room != null)
            GlassSegmentedControl<bool>(
              selected: _allRooms,
              segments: {
                false: Text(
                  _room!.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                true: const Text('All rooms'),
              },
              onChanged: (value) {
                setState(() => _allRooms = value);
                _changed(_input.text);
              },
            ),
          const SizedBox(height: 10),
          const Text(
            'Search stays on this device and covers cached text. Older history and messages without keys may be missing.',
            style: TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 12),
          if (_searching) const BloatProgress(),
          if (_error != null)
            Semantics(
              liveRegion: true,
              child: Text(
                _error!,
                style: TextStyle(color: BloatTheme.of(context).colors.error),
              ),
            ),
          if (_snapshot case final snapshot?)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                '${snapshot.results.length} matches · ${snapshot.scannedEvents} cached events · ${snapshot.scannedRooms} rooms${snapshot.limited ? ' · Limit reached; narrow your search' : ''}',
                key: const ValueKey('cached-search-coverage'),
                style: BloatTheme.of(context).text.small,
              ),
            ),
          Expanded(
            child: _snapshot == null
                ? const SizedBox.shrink()
                : _snapshot!.results.isEmpty
                ? const Center(child: Text('No matches in cached messages'))
                : ListView.separated(
                    itemCount: _snapshot!.results.length,
                    separatorBuilder: (_, _) => const BloatDivider(height: 1),
                    itemBuilder: (context, index) {
                      final match = _snapshot!.results[index];
                      final accountId = _allAccounts
                          ? _resultAccounts[index]
                          : _accountId;
                      final owner = widget.navigation == null
                          ? widget.controller
                          : widget.navigation?.account(accountId)?.controller;
                      final securityBackend =
                          owner?.accountBackend ??
                          (widget.navigation == null &&
                                  widget.backend is ChatBackend
                              ? widget.backend as ChatBackend
                              : null);
                      return GlassButton(
                        borderRadius: BorderRadius.circular(6),
                        style: GlassButtonStyle.plain,
                        onPressed: () => Navigator.pop(
                          context,
                          accountId == null ? match : (accountId, match),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (_allAccounts && accountId != null)
                                Text(
                                  widget.navigation!
                                          .account(accountId)
                                          ?.userId ??
                                      'Account unavailable',
                                  style: BloatTheme.of(context).text.small,
                                ),
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Flexible(
                                    child: Text(
                                      '${match.roomName} · ${match.senderId}',
                                      textAlign: TextAlign.left,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  if (match.authenticity.warning
                                      case final warning?) ...[
                                    const SizedBox(width: 4),
                                    MessageWarningIcon(
                                      message: warning,
                                      onPressed: () =>
                                          showMessageSecurityDetails(
                                            context,
                                            authenticity: match.authenticity,
                                            senderId: match.senderId,
                                            backend: securityBackend,
                                            controller: owner,
                                          ),
                                    ),
                                  ],
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text(
                                match.body,
                                textAlign: TextAlign.left,
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                match.timestampKnown
                                    ? bloatTimestamp(context, match.timestamp)
                                    : 'Unknown message time',
                                style: BloatTheme.of(context).text.small,
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    ),
    actions: [
      BloatTextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Done'),
      ),
    ],
  );
}
