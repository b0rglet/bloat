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
import '../../core/history_backend.dart';
import '../../core/models.dart';
import '../../platform/desktop_services.dart';
import 'history_export_dialog.dart';
import 'archived_message_dialog.dart';

Future<void> showCachedSearch(
  BuildContext context,
  ChatController controller, {
  AccountNavigation? navigation,
}) async {
  final backend = controller.backend;
  if (backend is! CachedSearchBackend) return;
  final room = controller.timeline.value.room;
  final accountId = navigation?.accounts
      .where((account) => identical(account.controller, controller))
      .firstOrNull
      ?.id;
  final reveal = controller.obscureConversation();
  Object? result;
  try {
    result = await showBloatDialog<Object>(
      context: context,
      builder: (_) => CachedSearchDialog(
        backend: backend as CachedSearchBackend,
        controller: controller,
        room: room,
        navigation: navigation,
        accountId: accountId,
      ),
    );
  } finally {
    reveal();
  }
  if (result == null) return;
  if (result case (String accountId, CachedMessageMatch match)) {
    try {
      await navigation!.openRoom(
        (accountId: accountId, roomId: match.roomId),
        eventId: match.eventId,
        threadRoot: match.threadRoot,
      );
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
  try {
    if (rooms.isEmpty) {
      throw const ChatFailure(
        'This conversation is no longer available in this account.',
      );
    }
    await controller.navigateToCachedEvent(
      rooms.first,
      match.eventId,
      threadRoot: match.threadRoot,
    );
  } on ChatFailure catch (error) {
    if (context.mounted) showBloatNotice(context, error.message);
  }
}

Future<void> showArchivedSearch(
  BuildContext context,
  AccountNavigation navigation,
) async {
  final result = await showBloatDialog<Object>(
    context: context,
    builder: (_) =>
        CachedSearchDialog(navigation: navigation, initialAllAccounts: true),
  );
  if (result case (String id, CachedMessageMatch match)) {
    try {
      await navigation.openRoom(
        (accountId: id, roomId: match.roomId),
        eventId: match.eventId,
        threadRoot: match.threadRoot,
      );
    } on ChatFailure catch (error) {
      if (context.mounted) showBloatNotice(context, error.message);
    }
  }
}

class CachedSearchDialog extends StatefulWidget {
  const CachedSearchDialog({
    super.key,
    this.backend,
    this.initialAllAccounts = false,
    this.room,
    this.navigation,
    this.accountId,
    this.controller,
  });
  final CachedSearchBackend? backend;
  final bool initialAllAccounts;
  final ChatRoom? room;
  final AccountNavigation? navigation;
  final String? accountId;
  final ChatController? controller;
  @override
  State<CachedSearchDialog> createState() => _CachedSearchDialogState();
}

class _CachedSearchDialogState extends State<CachedSearchDialog> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  Timer? _debounce;
  StreamSubscription<CachedSearchSnapshot>? _subscription;
  CachedSearchSnapshot? _snapshot;
  String? _error;
  bool _allRooms = false, _searching = false;
  int _generation = 0;
  bool _allAccounts = false;
  bool _loadingMore = false;
  int _visibleResults = 100;
  final _requestedAccountPages = <String>{};
  final _accountSubscriptions =
      <String, StreamSubscription<CachedSearchSnapshot>>{};
  final _accountSnapshots = <String, CachedSearchSnapshot>{};
  final _accountErrors = <String, String>{};
  final _pendingAccounts = <String>{};
  final _resultAccounts = <String>[];
  StreamSubscription<HistoryProgress>? _historySubscription;
  HistoryProgress? _historyProgress;
  bool _loadingHistory = false;
  String? _historyMessage;
  int _historyGeneration = 0;
  late String? _accountId = widget.accountId;
  List<AccountView>? _observedAccounts;
  Map<String, ArchivedHistoryBackend>? _observedArchives;
  String? _observedArchiveError;
  Map<String, CachedSearchBackend?> _owners = const {};
  ChatRoom? get _room => _accountId == widget.accountId ? widget.room : null;
  CachedSearchBackend? get _backend =>
      widget.navigation == null ? widget.backend : _owners[_accountId];
  String _label(String? id) {
    final backend = _owners[id];
    if (backend is ArchivedHistoryBackend) {
      return '${backend.userId} · Archived · ${backend.deviceId}';
    }
    return widget.navigation?.account(id)?.userId ?? 'Choose account';
  }

  Map<String, CachedSearchBackend?> _sources(AccountNavigation navigation) => {
    ...navigation.archives,
    for (final account in navigation.accounts)
      if (!navigation.archives.containsKey(account.id) ||
          !account.removing && account.controller != null)
        account.id:
            !account.removing &&
                account.controller?.backend is CachedSearchBackend
            ? account.controller!.backend as CachedSearchBackend
            : null,
  };
  @override
  void initState() {
    super.initState();
    _allAccounts = widget.initialAllAccounts;
    _allRooms = _room == null;
    _observeAccounts();
  }

  void _observeAccounts() {
    final navigation = widget.navigation;
    if (navigation == null) return;
    _observedAccounts = navigation.accounts;
    _observedArchives = navigation.archives;
    _observedArchiveError = navigation.archiveError;
    _owners = _sources(navigation);
    navigation.addListener(_accountsChanged);
  }

  void _accountsChanged() {
    final navigation = widget.navigation!;
    if (identical(navigation.accounts, _observedAccounts) &&
        identical(navigation.archives, _observedArchives) &&
        navigation.archiveError == _observedArchiveError) {
      return;
    }
    _observedAccounts = navigation.accounts;
    _observedArchives = navigation.archives;
    _observedArchiveError = navigation.archiveError;
    final previous = _owners;
    _owners = _sources(navigation);
    final changed = {...previous.keys, ..._owners.keys}
        .where(
          (id) =>
              !identical(previous[id], _owners[id]) ||
              previous.containsKey(id) != _owners.containsKey(id),
        )
        .toList();
    if (_allAccounts &&
        changed.isNotEmpty &&
        _input.text.trim().runes.length >= 2 &&
        _debounce?.isActive != true) {
      for (final id in changed) {
        unawaited(_accountSubscriptions.remove(id)?.cancel());
        _pendingAccounts.remove(id);
        _requestedAccountPages.remove(id);
        _accountErrors.remove(id);
        if (_owners[id] is! ArchivedHistoryBackend) {
          _accountSnapshots.remove(id);
        }
      }
      _searchAccounts(
        _input.text.trim(),
        _generation,
        ids: changed.where(_owners.containsKey),
      );
    } else if (!_allAccounts && changed.contains(_accountId)) {
      _clearHistory();
      _changed(
        _input.text,
        immediate: true,
        preserve: _backend is ArchivedHistoryBackend,
      );
    } else {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(CachedSearchDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.navigation != widget.navigation ||
        oldWidget.backend != widget.backend ||
        oldWidget.accountId != widget.accountId ||
        oldWidget.room?.id != widget.room?.id) {
      oldWidget.navigation?.removeListener(_accountsChanged);
      _observeAccounts();
      _accountId = widget.accountId;
      _allAccounts = false;
      _allRooms = _room == null;
      _clearHistory();
      _changed(_input.text, immediate: true);
    }
  }

  @override
  void dispose() {
    widget.navigation?.removeListener(_accountsChanged);
    unawaited(_cancelHistory());
    _generation++;
    _debounce?.cancel();
    unawaited(_subscription?.cancel());
    for (final subscription in _accountSubscriptions.values) {
      unawaited(subscription.cancel());
    }
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _cancelHistory() async {
    _historyGeneration++;
    final subscription = _historySubscription;
    _historySubscription = null;
    try {
      await subscription?.cancel();
    } catch (_) {
      /* Disposed search owns no further history work. */
    }
  }

  void _clearHistory() {
    unawaited(_cancelHistory());
    _loadingHistory = false;
    _historyProgress = null;
    _historyMessage = null;
  }

  void _stopHistory() {
    // Detach callbacks immediately; native cancellation acknowledgement may
    // arrive later and must not leave the stopped operation visibly running.
    unawaited(_cancelHistory());
    setState(() {
      _loadingHistory = false;
      _historyMessage =
          'Loading stopped. Already loaded messages remain searchable.';
    });
    _searchLoadedHistory(_historyProgress);
  }

  void _searchLoadedHistory(HistoryProgress? progress) {
    if ((progress?.events ?? 0) > 0 && _input.text.trim().runes.length >= 2) {
      _changed(_input.text, immediate: true);
    }
  }

  void _loadHistory() {
    final backend = _backend;
    final room = _room;
    if (_loadingHistory ||
        _historyProgress?.reachedStart == true ||
        backend is! HistoryBackend ||
        room == null ||
        _allRooms ||
        _allAccounts) {
      return;
    }
    final generation = ++_historyGeneration;
    setState(() {
      _loadingHistory = true;
      _historyProgress = null;
      _historyMessage = null;
    });
    void failed(Object error) {
      if (!mounted || generation != _historyGeneration) return;
      _historyGeneration++;
      setState(() {
        _loadingHistory = false;
        _historyMessage = error is ChatFailure
            ? error.message
            : 'Could not load older history. Try again.';
      });
      _searchLoadedHistory(_historyProgress);
    }

    try {
      _historySubscription = (backend as HistoryBackend)
          .loadHistory(room.id)
          .listen(
            (progress) {
              if (!mounted || generation != _historyGeneration) return;
              setState(() {
                _historyProgress = progress;
                if (progress.finished) {
                  _loadingHistory = false;
                  _historyMessage = progress.reachedStart
                      ? 'Beginning of available history reached. Messages without keys may still be missing.'
                      : '${progress.events} history events checked. Load again to continue further back.';
                }
              });
              if (progress.finished) _searchLoadedHistory(progress);
            },
            onError: failed,
            cancelOnError: true,
            onDone: () {
              if (mounted &&
                  generation == _historyGeneration &&
                  _historyProgress?.finished != true) {
                failed(
                  const ChatFailure(
                    'History loading ended early. Already loaded messages have been kept.',
                  ),
                );
              }
            },
          );
    } catch (error) {
      failed(error);
    }
  }

  void _exportHistory() {
    final backend = _backend, room = _room;
    if (backend is! HistoryBackend || room == null) return;
    showBloatDialog<void>(
      context: context,
      builder: (_) =>
          HistoryExportDialog(backend: backend as HistoryBackend, room: room),
    );
  }

  void _changed(String _, {bool immediate = false, bool preserve = false}) {
    if (!preserve && _scroll.hasClients) _scroll.jumpTo(0);
    _debounce?.cancel();
    unawaited(_subscription?.cancel());
    _subscription = null;
    for (final subscription in _accountSubscriptions.values) {
      unawaited(subscription.cancel());
    }
    _accountSubscriptions.clear();
    _accountSnapshots.clear();
    _accountErrors.clear();
    _pendingAccounts.clear();
    _resultAccounts.clear();
    _requestedAccountPages.clear();
    _visibleResults = 100;
    _loadingMore = false;
    final generation = ++_generation;
    setState(() {
      if (!preserve) _snapshot = null;
      _error = null;
      _searching = _input.text.trim().runes.length >= 2;
    });
    if (!_searching) return;
    if (_allAccounts) {
      final query = _input.text.trim();
      _debounce = Timer(
        immediate ? Duration.zero : const Duration(milliseconds: 100),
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
    _debounce = Timer(
      immediate ? Duration.zero : const Duration(milliseconds: 100),
      () {
        void failed(Object error) {
          if (!mounted || generation != _generation) return;
          setState(() {
            _searching = false;
            if (_snapshot?.complete != true) _snapshot = null;
            _loadingMore = false;
            _error = error is ChatFailure
                ? error.message
                : 'Could not search cached messages. Try again.';
          });
        }

        try {
          _subscription = backend
              .searchCachedMessages(
                _input.text.trim(),
                roomId: _allRooms ? null : _room?.id,
              )
              .listen(
                (snapshot) {
                  if (mounted && generation == _generation) {
                    if (snapshot.invalidated) {
                      _invalidateResults();
                      return;
                    }
                    setState(() {
                      if (!preserve ||
                          snapshot.complete ||
                          _snapshot?.complete != true) {
                        _snapshot = _mergePage(_snapshot, snapshot);
                      }
                      _searching = !snapshot.complete;
                      _loadingMore = false;
                      _error = null;
                    });
                  }
                },
                onError: failed,
                onDone: () {
                  if (mounted &&
                      generation == _generation &&
                      _error == null &&
                      (_searching ||
                          _loadingMore ||
                          _snapshot?.limited == true &&
                              _snapshot!.searchId != 0)) {
                    failed(
                      ChatFailure(
                        _snapshot?.complete == true
                            ? 'Search ended before the next page arrived. Refresh search to continue.'
                            : 'Search ended before results arrived. Try again.',
                      ),
                    );
                  }
                },
              );
        } catch (error) {
          failed(error);
        }
      },
    );
  }

  void _searchAccounts(String query, int generation, {Iterable<String>? ids}) {
    final sources = (ids ?? _owners.keys).toList();
    _pendingAccounts.addAll(sources);
    for (final id in sources) {
      final backend = _owners[id];
      bool current() =>
          mounted &&
          generation == _generation &&
          identical(_owners[id], backend);
      if (backend == null) {
        _pendingAccounts.remove(id);
        _accountErrors[id] = '${_label(id)}: account unavailable';
        continue;
      }
      void failed(Object error) {
        if (!current()) return;
        _pendingAccounts.remove(id);
        _requestedAccountPages.remove(id);
        if (_accountSnapshots[id]?.complete != true) {
          _accountSnapshots.remove(id);
        }
        _accountErrors[id] =
            '${_label(id)}: ${error is ChatFailure ? error.message : 'search unavailable'}';
        _publishAccounts(generation);
      }

      try {
        _accountSubscriptions[id] = backend
            .searchCachedMessages(query)
            .listen(
              (snapshot) {
                if (!current()) return;
                if (snapshot.invalidated) {
                  _invalidateResults();
                  return;
                }
                if (snapshot.complete) _pendingAccounts.remove(id);
                _accountErrors.remove(id);
                _requestedAccountPages.remove(id);
                if (snapshot.complete ||
                    _accountSnapshots[id]?.complete != true) {
                  _accountSnapshots[id] = _mergePage(
                    _accountSnapshots[id],
                    snapshot,
                  );
                }
                _publishAccounts(generation);
              },
              onError: failed,
              onDone: () {
                if (!current() || _accountErrors.containsKey(id)) {
                  return;
                }
                if (_pendingAccounts.contains(id)) {
                  failed(
                    const ChatFailure(
                      'Search ended before results arrived. Try again.',
                    ),
                  );
                  return;
                }
                if (_requestedAccountPages.contains(id) ||
                    _accountSnapshots[id]?.limited == true &&
                        _accountSnapshots[id]!.searchId != 0) {
                  failed(
                    const ChatFailure(
                      'Search ended before the next page arrived. Refresh search to try again.',
                    ),
                  );
                  return;
                }
                _pendingAccounts.remove(id);
                _publishAccounts(generation);
              },
            );
      } catch (error) {
        failed(error);
      }
    }
    _publishAccounts(generation);
  }

  void _publishAccounts(int generation) {
    if (!mounted || generation != _generation) return;
    final hits = <(String, CachedMessageMatch)>[
      for (final entry in _accountSnapshots.entries)
        for (final match in entry.value.results) (entry.key, match),
    ]..sort(_compareHits);
    // Publish ready accounts immediately. Once all initial snapshots arrive,
    // fill missing tails before exposing the combined page's continuation.
    final cutoff = hits.length >= _visibleResults
        ? hits[_visibleResults - 1]
        : null;
    for (final entry in _accountSnapshots.entries) {
      final snapshot = entry.value;
      if (_pendingAccounts.isNotEmpty ||
          !snapshot.complete ||
          !snapshot.limited ||
          snapshot.searchId == 0 ||
          _requestedAccountPages.contains(entry.key) ||
          _accountErrors.containsKey(entry.key)) {
        continue;
      }
      final tail = snapshot.results.lastOrNull;
      if (cutoff != null &&
          tail != null &&
          _compareHits((entry.key, tail), cutoff) >= 0) {
        continue;
      }
      final backend = _owners[entry.key];
      if (backend is! PagedCachedSearchBackend) continue;
      _requestedAccountPages.add(entry.key);
      unawaited(
        backend.nextCachedSearchPage(snapshot.searchId).catchError((
          Object error,
        ) {
          if (!mounted ||
              generation != _generation ||
              !identical(_owners[entry.key], backend)) {
            return;
          }
          _requestedAccountPages.remove(entry.key);
          _accountErrors[entry.key] = error is ChatFailure
              ? error.message
              : 'Could not load more matches.';
          _publishAccounts(generation);
        }),
      );
    }
    if (_requestedAccountPages.isNotEmpty) {
      setState(() {
        _loadingMore = true;
      });
      return;
    }
    final visible = hits.take(_visibleResults).toList();
    _resultAccounts
      ..clear()
      ..addAll(visible.map((hit) => hit.$1));
    setState(() {
      _searching = _pendingAccounts.isNotEmpty;
      _loadingMore = false;
      _error = _accountErrors.isEmpty ? null : _accountErrors.values.join('\n');
      _snapshot = CachedSearchSnapshot(
        results: visible.map((hit) => hit.$2).toList(),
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
        limited:
            !_searching &&
            (hits.length > visible.length ||
                _accountSnapshots.entries.any(
                  (entry) =>
                      entry.value.limited &&
                      entry.value.searchId != 0 &&
                      !_accountErrors.containsKey(entry.key) &&
                      _owners[entry.key] is PagedCachedSearchBackend,
                )),
        pendingEvents: _accountSnapshots.values.fold(
          0,
          (sum, value) => sum + value.pendingEvents,
        ),
      );
    });
  }

  void _invalidateResults() {
    _generation++;
    unawaited(_subscription?.cancel());
    _subscription = null;
    for (final subscription in _accountSubscriptions.values) {
      unawaited(subscription.cancel());
    }
    _accountSubscriptions.clear();
    _accountSnapshots.clear();
    _pendingAccounts.clear();
    _requestedAccountPages.clear();
    _resultAccounts.clear();
    setState(() {
      _snapshot = null;
      _loadingMore = false;
      _searching = false;
      _error =
          'Message history changed. Refresh search to see current results.';
    });
  }

  int _compareHits(
    (String, CachedMessageMatch) a,
    (String, CachedMessageMatch) b,
  ) {
    final byTime = b.$2.chronologicalOrder.compareTo(a.$2.chronologicalOrder);
    if (byTime != 0) return byTime;
    final byAccount = a.$1.compareTo(b.$1);
    if (byAccount != 0) return byAccount;
    final byOrder = b.$2.orderKey.compareTo(a.$2.orderKey);
    return byOrder != 0 ? byOrder : a.$2.eventId.compareTo(b.$2.eventId);
  }

  CachedSearchSnapshot _mergePage(
    CachedSearchSnapshot? previous,
    CachedSearchSnapshot incoming,
  ) {
    if (previous == null ||
        incoming.searchId == 0 ||
        incoming.page == 0 ||
        previous.searchId != incoming.searchId) {
      return incoming;
    }
    if (incoming.page <= previous.page) return previous;
    return CachedSearchSnapshot(
      results: [...previous.results, ...incoming.results],
      scannedEvents: incoming.scannedEvents,
      scannedRooms: incoming.scannedRooms,
      complete: incoming.complete,
      limited: incoming.limited,
      searchId: incoming.searchId,
      page: incoming.page,
      pendingEvents: incoming.pendingEvents,
    );
  }

  Future<void> _loadMore() async {
    if (_loadingMore || _searching) return;
    if (_allAccounts) {
      _visibleResults += 100;
      _publishAccounts(_generation);
      return;
    }
    final backend = _backend;
    final snapshot = _snapshot;
    if (backend is! PagedCachedSearchBackend || snapshot == null) return;
    final generation = _generation;
    setState(() {
      _loadingMore = true;
    });
    try {
      await backend.nextCachedSearchPage(snapshot.searchId);
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() {
          _loadingMore = false;
          _error = error is ChatFailure
              ? error.message
              : 'Could not load more matches.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: const Text('Search messages'),
    content: SizedBox(
      width: 620,
      height:
          !_allAccounts &&
              !_allRooms &&
              _room != null &&
              _backend is HistoryBackend
          ? 570
          : 470,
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
            onSubmitted: (value) {
              if (_debounce?.isActive == true) _changed(value, immediate: true);
            },
          ),
          const SizedBox(height: 10),
          Expanded(
            child: CustomScrollView(
              controller: _scroll,
              slivers: [
                SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (widget.navigation != null &&
                          (_owners.length > 1 ||
                              _allAccounts ||
                              _backend == null &&
                                  widget.navigation!.accounts.isNotEmpty)) ...[
                        BloatMenuButton<String>(
                          key: const ValueKey('search-account'),
                          tooltip: 'Search account',
                          icon: Text(
                            _allAccounts ? 'All accounts' : _label(_accountId),
                          ),
                          itemBuilder: (_) => [
                            const BloatMenuItem(
                              value: '',
                              child: Text('All accounts'),
                            ),
                            for (final id in _owners.keys)
                              BloatMenuItem(
                                value: id,
                                enabled: _owners[id] != null,
                                child: Text(_label(id)),
                              ),
                          ],
                          onSelected: (id) {
                            setState(() {
                              _clearHistory();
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
                            setState(() {
                              _clearHistory();
                              _allRooms = value;
                            });
                            _changed(_input.text);
                          },
                        ),
                      const SizedBox(height: 10),
                      const Text(
                        'Search stays on this device and covers cached text. Older history and messages without keys may be missing.',
                        style: TextStyle(fontSize: 12),
                      ),
                      const SizedBox(height: 12),
                      if (!_allAccounts &&
                          !_allRooms &&
                          _room != null &&
                          _backend is HistoryBackend) ...[
                        Wrap(
                          spacing: 10,
                          runSpacing: 6,
                          children: [
                            BloatSecondaryButton(
                              onPressed:
                                  _loadingHistory ||
                                      _historyProgress?.reachedStart == true
                                  ? null
                                  : _loadHistory,
                              child: const Text('Load older history'),
                            ),
                            if (_loadingHistory)
                              BloatTextButton(
                                onPressed: _stopHistory,
                                child: const Text('Cancel history loading'),
                              ),
                            if (const DesktopServices().filesAvailable)
                              BloatTextButton(
                                onPressed: _loadingHistory
                                    ? null
                                    : _exportHistory,
                                child: const Text('Export cached text…'),
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _loadingHistory
                              ? 'Loading older history… ${_historyProgress?.events ?? 0} events checked'
                              : _historyMessage ?? 'Load earlier messages to include them in search. Your read position will not change.',
                          style: BloatTheme.of(context).text.small,
                        ),
                        const SizedBox(height: 10),
                      ],
                      if (widget.navigation?.archiveError
                          case final warning?) ...[
                        Text(warning),
                        if (widget.navigation?.retryArchives != null)
                          BloatTextButton(
                            onPressed: widget.navigation?.retryArchives,
                            child: const Text('Retry archives'),
                          ),
                      ],
                      if (_searching) const BloatProgress(),
                      if (_error != null)
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            _error!,
                            style: TextStyle(
                              color: BloatTheme.of(context).colors.error,
                            ),
                          ),
                        ),
                      if (_error != null)
                        BloatTextButton(
                          onPressed: () => _changed(_input.text),
                          child: const Text('Retry search'),
                        ),
                      if (!_searching && _error == null && _snapshot == null)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 20),
                          child: Text(
                            'Type at least two characters to search.',
                          ),
                        ),
                      if (_snapshot case final snapshot?)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text(
                            snapshot.complete
                                ? '${snapshot.results.length} matches loaded · ${snapshot.scannedEvents} indexed messages · ${snapshot.scannedRooms} rooms'
                                : _allAccounts && snapshot.results.isNotEmpty
                                ? '${snapshot.results.length} matches so far · searching ${_pendingAccounts.length} more ${_pendingAccounts.length == 1 ? "account" : "accounts"}'
                                : 'Preparing local search: ${snapshot.scannedEvents} indexed · ${snapshot.pendingEvents} stored changes remaining',
                            key: const ValueKey('cached-search-coverage'),
                            style: BloatTheme.of(context).text.small,
                          ),
                        ),
                    ],
                  ),
                ),
                if (_snapshot?.complete == true &&
                    _snapshot?.results.isEmpty == true)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 20),
                      child: Text(
                        _error != null || _snapshot!.limited
                            ? 'No matches in the available results'
                            : 'No matches in cached messages',
                      ),
                    ),
                  ),
                if (_snapshot?.results.isNotEmpty == true)
                  SliverList(
                    delegate: SliverChildBuilderDelegate((context, index) {
                      if (index.isOdd) return const BloatDivider(height: 1);
                      index = index ~/ 2;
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
                        key: ValueKey(
                          '$accountId/${match.roomId}/${match.eventId}',
                        ),
                        borderRadius: BorderRadius.circular(6),
                        style: GlassButtonStyle.plain,
                        onPressed: () {
                          final source = _owners[accountId];
                          if (source is ArchivedHistoryBackend) {
                            showBloatDialog<void>(
                              context: context,
                              builder: (_) => ArchivedMessageDialog(
                                archive: source,
                                match: match,
                              ),
                            );
                          } else if (widget.navigation == null ||
                              source != null) {
                            Navigator.pop(
                              context,
                              accountId == null ? match : (accountId, match),
                            );
                          }
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (_allAccounts && accountId != null)
                                Text(
                                  _label(accountId),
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
                                searchMatchExcerpt(
                                  match.body,
                                  _input.text.trim(),
                                ),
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
                    }, childCount: _snapshot!.results.length * 2 - 1),
                  ),
                if (_snapshot?.limited == true &&
                    (_allAccounts ||
                        _error == null &&
                            _snapshot!.searchId != 0 &&
                            _backend is PagedCachedSearchBackend))
                  SliverToBoxAdapter(
                    child: BloatTextButton(
                      key: const ValueKey('cached-search-load-more'),
                      onPressed: _loadingMore || _searching ? null : _loadMore,
                      child: Text(
                        _loadingMore ? 'Loading matches…' : 'Load more matches',
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
    actions: [
      if (_snapshot?.complete == true)
        BloatTextButton(
          onPressed: () => _changed(_input.text),
          child: const Text('Refresh results'),
        ),
      BloatTextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Done'),
      ),
    ],
  );
}

final _excerptWhitespace = RegExp(r'\s+');

/// Include the match in the visible excerpt, even for a large pasted log.
/// Only normalize the visible slice on the ordinary literal-search path.
String searchMatchExcerpt(String body, String query) {
  if (body.length <= 320 || _excerptEdge(body, 0, 320) == body.length) {
    return body.replaceAll(_excerptWhitespace, ' ');
  }
  var source = body, needle = query;
  var match = _excerptMatchOffset(source, needle);
  if (match < 0) {
    // A display match can span line breaks or runs of spaces.
    source = body.replaceAll(_excerptWhitespace, ' ');
    needle = query.replaceAll(_excerptWhitespace, ' ');
    match = _excerptMatchOffset(source, needle);
  }
  final start = _excerptEdge(
    source,
    match < 0 ? 0 : match,
    24,
    backwards: true,
  );
  final length = (needle.runes.length + 24).clamp(320, 512);
  final end = _excerptEdge(source, start, length);
  final text = source.substring(start, end).replaceAll(_excerptWhitespace, ' ');
  return '${start > 0 ? '…' : ''}$text${end < source.length ? '…' : ''}';
}

// Count a run of whitespace as one displayed character in either direction.
int _excerptEdge(
  String source,
  int position,
  int limit, {
  bool backwards = false,
}) {
  final cursor = RuneIterator.at(source, position);
  var edge = position, count = 0;
  var previousSpace = false;
  while (backwards ? cursor.movePrevious() : cursor.moveNext()) {
    final rune = cursor.current;
    final space = rune < 128
        ? rune == 32 || (rune >= 9 && rune <= 13)
        : _excerptWhitespace.hasMatch(cursor.currentAsString);
    if (!space || !previousSpace) {
      if (count == limit) break;
      count++;
    }
    previousSpace = space;
    edge = backwards ? cursor.rawIndex : cursor.rawIndex + cursor.currentSize;
  }
  return edge;
}

int _excerptMatchOffset(String source, String query) {
  final folded = source.toLowerCase();
  final offset = folded.indexOf(query.toLowerCase());
  if (offset <= 0) return offset;
  // When lowercasing preserves the UTF-16 offsets, use the index directly.
  // Fall back to rune boundaries for input beginning in a surrogate pair.
  if (folded.length == source.length &&
      (source.codeUnitAt(offset) & 0xfc00) != 0xdc00) {
    return offset;
  }
  // Full Unicode lowercase can expand a rune. Map the folded offset back
  // without materializing a list of all code points or splitting a pair.
  final cursor = RuneIterator(source);
  var foldedUnits = 0;
  while (cursor.moveNext()) {
    final width = cursor.current < 128
        ? 1
        : cursor.currentAsString.toLowerCase().length;
    if (foldedUnits + width > offset) return cursor.rawIndex;
    foldedUnits += width;
    if (foldedUnits == offset) return cursor.rawIndex + cursor.currentSize;
  }
  return source.length;
}
