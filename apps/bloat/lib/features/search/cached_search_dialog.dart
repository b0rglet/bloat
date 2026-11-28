import 'dart:async';

import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/message_warning_icon.dart';
import '../../app/mobile_sheet.dart';
import '../../app/native_widgets.dart';
import '../../app/symbols.dart';
import '../../core/account_navigation.dart';
import '../../core/chat_backend.dart';
import '../../core/chat_controller.dart';
import '../../core/history_backend.dart';
import '../../core/maintenance_backend.dart';
import '../../core/models.dart';
import '../../platform/desktop_services.dart';
import '../account/user_verification.dart';
import 'archived_message_dialog.dart';
import 'combined_search_results.dart';
import 'history_export_dialog.dart';
import '../../platform/mobile_platform.dart';

Future<void> showCachedSearch(
  BuildContext context,
  ChatController controller, {
  AccountNavigation? navigation,
  bool conversationOnly = false,
  String? threadRoot,
}) async {
  assert(threadRoot == null || conversationOnly);
  final backend = controller.backend;
  if (backend is! CachedSearchBackend) return;
  final room = conversationOnly
      ? controller.selection.value
      : controller.timeline.value.room;
  if (conversationOnly && room == null) return;
  final accountId = navigation?.accounts
      .where((account) => identical(account.controller, controller))
      .firstOrNull
      ?.id;
  final reveal = controller.obscureConversation();
  Object? result;
  try {
    Widget dialog(BuildContext _) => CachedSearchDialog(
      backend: backend as CachedSearchBackend,
      controller: controller,
      room: room,
      navigation: navigation,
      accountId: accountId,
      conversationOnly: conversationOnly,
      threadRoot: threadRoot,
    );
    result =
        conversationOnly && isMobilePlatform(GlassTheme.platformOf(context))
        ? await showBloatActionSheet<Object>(context: context, builder: dialog)
        : await showBloatDialog<Object>(context: context, builder: dialog);
  } finally {
    reveal();
  }
  if (result == null) return;
  if (conversationOnly &&
      (controller.selection.value?.id != room?.id ||
          threadRoot != null &&
              controller.threadTargetRoot.value != threadRoot)) {
    return;
  }
  if (result case (String accountId, CachedMessageMatch match)) {
    try {
      await navigation!.openRoom(
        (accountId: accountId, roomId: match.roomId),
        eventId: match.eventId,
        threadRoot: match.threadRoot,
        searchResult: true,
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
    if (threadRoot != null && match.eventId == threadRoot) {
      // The original has its own pinned row and reveal indicator in a thread.
      controller.clearSearchHighlight();
      await controller.openThread(rooms.first, threadRoot, eventId: threadRoot);
      return;
    }
    await controller.navigateToCachedEvent(
      rooms.first,
      match.eventId,
      threadRoot: match.threadRoot,
      searchResult: true,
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
        searchResult: true,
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
    this.conversationOnly = false,
    this.threadRoot,
    this.room,
    this.navigation,
    this.accountId,
    this.controller,
  });
  final CachedSearchBackend? backend;
  final bool initialAllAccounts, conversationOnly;
  final String? threadRoot;
  final ChatRoom? room;
  final AccountNavigation? navigation;
  final String? accountId;
  final ChatController? controller;
  @override
  State<CachedSearchDialog> createState() => _CachedSearchDialogState();
}

class _CachedSearchDialogState extends State<CachedSearchDialog> {
  final _input = TextEditingController();
  String _query = '';
  final _scroll = ScrollController();
  Timer? _debounce;
  StreamSubscription<CachedSearchSnapshot>? _subscription;
  CachedSearchSnapshot? _snapshot;
  // During a refresh, keep the visible rows until their replacement has
  // caught up to the same depth so the scroll position stays valid.
  CachedSearchSnapshot? _singlePage;
  List<CachedMessageMatch>? _singlePageRows;
  String? _error;
  bool _allRooms = false, _searching = false;
  // The index changed under the visible rows (an edit, redaction or late
  // decryption). They stay in place until the refresh replaces them, but
  // cannot be opened.
  bool _stale = false;
  double _previousViewportHeight = 0;
  int _generation = 0;
  bool _allAccounts = false;
  bool _loadingMore = false, _pageCheckScheduled = false;
  int _visibleResults = 100;
  final _requestedAccountPages = <String>{};
  final _accountSubscriptions =
      <String, StreamSubscription<CachedSearchSnapshot>>{};
  var _combined = CombinedSearchResults();
  final _accountRuns = <String, Object>{};
  final _accountErrors = <String, String>{};
  final _pendingAccounts = <String>{};
  List<String> _resultAccounts = const [];
  StreamSubscription<HistoryProgress>? _historySubscription;
  Timer? _emptyHistoryDelay;
  HistoryProgress? _historyProgress;
  bool _loadingHistory = false, _historyPaused = false;
  int _checkedEvents = 0;
  int _restoreResultCount = 0;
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
  bool get _canLoadRoomHistory =>
      !_allAccounts &&
      !_allRooms &&
      _room != null &&
      _backend is HistoryBackend;

  String get _emptyMessage {
    if (_error != null ||
        _snapshot!.limited ||
        _allAccounts && widget.navigation?.archiveError != null) {
      return 'No matches in the available results';
    }
    if (_canLoadRoomHistory && _historyProgress?.reachedStart != true) {
      return _loadingHistory
          ? 'No matches yet in the indexed history'
          : 'No matches in the indexed portion of this room';
    }
    return _canLoadRoomHistory
        ? 'No matches in the available room history'
        : 'No matches in cached messages';
  }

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
    _scroll.addListener(_checkNextPage);
  }

  void _checkNextPage() {
    if (_pageCheckScheduled || _snapshot?.limited != true) return;
    _pageCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pageCheckScheduled = false;
      if (mounted &&
          _scroll.hasClients &&
          _scroll.position.extentAfter < 240 &&
          _snapshot?.limited == true &&
          (_allAccounts || _error == null) &&
          (_allAccounts || _snapshot!.searchId != 0)) {
        unawaited(_loadMore());
      }
    });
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
        _query.runes.length >= 2 &&
        _debounce?.isActive != true) {
      for (final id in changed) {
        _cancelAccount(id);
        _accountErrors.remove(id);
        if (_owners[id] is! ArchivedHistoryBackend) {
          _combined.remove(id);
        }
      }
      _searchAccounts(
        _query,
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
        oldWidget.room?.id != widget.room?.id ||
        oldWidget.threadRoot != widget.threadRoot) {
      oldWidget.navigation?.removeListener(_accountsChanged);
      _observeAccounts();
      _accountId = widget.accountId;
      _allAccounts = widget.initialAllAccounts;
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
    _clearAccountSearch();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _cancelHistory() async {
    _historyGeneration++;
    _emptyHistoryDelay?.cancel();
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
    _historyPaused = false;
    _checkedEvents = 0;
    _historyProgress = null;
    _historyMessage = null;
  }

  void _stopHistory() {
    // Detach callbacks immediately; native cancellation acknowledgement may
    // arrive later and must not leave the stopped operation visibly running.
    unawaited(_cancelHistory());
    setState(() {
      _loadingHistory = false;
      _historyPaused = true;
      _historyMessage =
          'Loading stopped. Already loaded messages remain searchable.';
    });
    _searchLoadedHistory(_historyProgress);
  }

  bool _searchLoadedHistory(
    HistoryProgress? progress, {
    bool finalBatch = true,
  }) {
    if (_query.runes.length < 2 ||
        (_checkedEvents == 0 && (progress?.events ?? 0) == 0)) {
      return false;
    }
    // Leave a reader browsing deeper pages in place during intermediate batches.
    if (finalBatch || (_snapshot?.page ?? 0) == 0) {
      _changed(_input.text, immediate: true, preserve: true);
      return true;
    }
    return false;
  }

  void _loadHistory() {
    final backend = _backend, room = _room;
    if (!_canLoadRoomHistory ||
        _historySubscription != null ||
        _emptyHistoryDelay?.isActive == true ||
        _historyProgress?.reachedStart == true ||
        backend is! HistoryBackend ||
        room == null) {
      return;
    }
    final generation = ++_historyGeneration;
    _checkedEvents += _historyProgress?.events ?? 0;
    setState(() {
      _loadingHistory = true;
      _historyPaused = false;
      _historyProgress = null;
      _historyMessage = null;
    });
    bool current() => mounted && generation == _historyGeneration;
    void failed(Object error) {
      if (!current()) return;
      _historyGeneration++;
      _historySubscription = null;
      setState(() {
        _loadingHistory = false;
        _historyPaused = true;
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
              if (!current()) return;
              setState(() {
                _historyProgress = progress;
                if (progress.reachedStart && progress.finished) {
                  _loadingHistory = false;
                  _historyMessage = 'Beginning of available history reached. Messages without decryption keys may still be missing.';
                }
              });
              if (progress.finished && progress.reachedStart) {
                _searchLoadedHistory(progress);
              }
            },
            onError: failed,
            cancelOnError: true,
            onDone: () {
              if (!current()) return;
              _historySubscription = null;
              final last = _historyProgress;
              if (last == null || !last.finished) {
                failed(
                  const ChatFailure(
                    'History loading ended early. Already loaded messages have been kept.',
                  ),
                );
                return;
              }
              if (last.reachedStart) return;
              if (last.events == 0) {
                // A filtered server page can be empty and still advance. Pace
                // consecutive empty batches without declaring history complete.
                _emptyHistoryDelay = Timer(const Duration(seconds: 1), () {
                  if (current()) _loadHistory();
                });
                return;
              }
              // Let the index publish this batch before scheduling more network
              // work. Otherwise a fast backfill can starve the foreground query.
              if (!_searchLoadedHistory(last, finalBatch: false)) {
                _loadHistory();
              }
            },
          );
    } catch (error) {
      failed(error);
    }
  }

  void _exportHistory() {
    final backend = _backend, room = _room;
    if (backend is! HistoryBackend || room == null) {
      return;
    }
    showBloatDialog<void>(
      context: context,
      builder: (_) =>
          HistoryExportDialog(backend: backend as HistoryBackend, room: room),
    );
  }

  void _cancelAccount(String id) {
    _accountRuns.remove(id);
    unawaited(_accountSubscriptions.remove(id)?.cancel());
    _pendingAccounts.remove(id);
    _requestedAccountPages.remove(id);
  }

  void _clearAccountSearch() {
    _accountRuns.clear();
    for (final subscription in _accountSubscriptions.values) {
      unawaited(subscription.cancel());
    }
    _accountSubscriptions.clear();
    _pendingAccounts.clear();
    _requestedAccountPages.clear();
    _accountErrors.clear();
    _combined.clear();
    _resultAccounts = const [];
  }

  void _retrySearch() {
    if (!_allAccounts || _accountErrors.isEmpty) {
      _changed(_input.text, immediate: true);
      return;
    }
    final ids = _accountErrors.keys.toList();
    for (final id in ids) {
      _cancelAccount(id);
      _accountErrors.remove(id);
    }
    _searchAccounts(_query, _generation, ids: ids);
  }

  void _changed(String input, {bool immediate = false, bool preserve = false}) {
    final query = _query = input.trim();
    if (_scroll.hasClients && _scroll.position.hasViewportDimension) {
      _previousViewportHeight = _scroll.position.viewportDimension;
    }
    if (!preserve && _scroll.hasClients) _scroll.jumpTo(0);
    _debounce?.cancel();
    unawaited(_subscription?.cancel());
    _subscription = null;
    _clearAccountSearch();
    _restoreResultCount = preserve ? (_snapshot?.results.length ?? 0) : 0;
    _visibleResults = 100;
    _singlePage = null;
    _singlePageRows = null;
    _loadingMore = false;
    final generation = ++_generation;
    setState(() {
      if (!preserve) {
        _snapshot = null;
        _stale = false;
      }
      _error = null;
      _searching = query.runes.length >= 2;
    });
    if (!_searching) {
      if (_loadingHistory || _historyPaused) _clearHistory();
      return;
    }
    if (_allAccounts) {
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
            if (_historySubscription == null && _loadingHistory) {
              _loadingHistory = false;
              _historyMessage =
                  'Older history will continue when the search is retried.';
            }
            if (_snapshot?.complete != true || _stale) {
              _snapshot = null;
              _stale = false;
            }
            _loadingMore = false;
            _error = error is ChatFailure
                ? error.message
                : 'Could not search cached messages. Try again.';
          });
        }

        try {
          final root = widget.threadRoot;
          final room = _room?.id;
          final matches =
              root != null &&
                  room != null &&
                  backend is ThreadCachedSearchBackend
              ? (backend as ThreadCachedSearchBackend).searchCachedThread(
                  query,
                  room,
                  root,
                  oldestFirst: _combined.oldestFirst,
                )
              : backend.searchCachedMessages(
                  query,
                  roomId: _allRooms ? null : room,
                  oldestFirst: _combined.oldestFirst,
                );
          _subscription = matches.listen(
            (snapshot) {
              if (mounted && generation == _generation) {
                if (snapshot.invalidated) {
                  if (_canLoadRoomHistory) {
                    // Loading older history stores edits and decrypts old
                    // messages, so this repeats while it runs. Clearing the
                    // list and scrolling to the top each time made results
                    // flicker; refresh behind the current rows instead.
                    _stale = _snapshot != null;
                    _changed(_input.text, immediate: true, preserve: true);
                  } else {
                    _invalidateResults();
                  }
                  return;
                }
                final page = _singlePage = _mergeSinglePage(snapshot);
                final restoring =
                    page.complete &&
                    page.limited &&
                    page.searchId != 0 &&
                    page.results.length < _restoreResultCount &&
                    backend is PagedCachedSearchBackend;
                setState(() {
                  if (!restoring &&
                      (!preserve ||
                          page.complete ||
                          _snapshot?.complete != true)) {
                    _snapshot = page;
                    if (page.complete) _stale = false;
                  }
                  _searching = !snapshot.complete;
                  _loadingMore = false;
                  _error = null;
                });
                if (snapshot.complete &&
                    _canLoadRoomHistory &&
                    !_historyPaused) {
                  _loadHistory();
                }
                if (snapshot.complete &&
                    snapshot.limited &&
                    snapshot.searchId != 0 &&
                    (restoring ||
                        page.results.isEmpty ||
                        widget.threadRoot != null &&
                            page.results.length < 30)) {
                  unawaited(_loadMore());
                } else {
                  _checkNextPage();
                }
              }
            },
            onError: failed,
            onDone: () {
              if (mounted &&
                  generation == _generation &&
                  _error == null &&
                  (_searching ||
                      _loadingMore ||
                      _snapshot?.limited == true && _snapshot!.searchId != 0)) {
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
      final run = Object();
      _accountRuns[id] = run;
      bool current() => mounted && identical(_accountRuns[id], run);
      if (backend == null) {
        _pendingAccounts.remove(id);
        _accountErrors[id] = '${_label(id)}: account unavailable';
        continue;
      }
      void failed(Object error) {
        if (!current()) return;
        _pendingAccounts.remove(id);
        _requestedAccountPages.remove(id);
        if (_combined.pageFor(id)?.complete != true) {
          _combined.remove(id);
        }
        _accountErrors[id] =
            '${_label(id)}: ${error is ChatFailure ? error.message : 'search unavailable'}';
        _publishAccounts(generation);
      }

      try {
        _accountSubscriptions[id] = backend
            .searchCachedMessages(query, oldestFirst: _combined.oldestFirst)
            .listen(
              (snapshot) {
                if (!current()) return;
                if (snapshot.invalidated) {
                  _cancelAccount(id);
                  _combined.remove(id);
                  _accountErrors[id] =
                      '${_label(id)}: Message history changed. Retry search to refresh this account.';
                  _publishAccounts(generation);
                  return;
                }
                if (snapshot.complete) _pendingAccounts.remove(id);
                _accountErrors.remove(id);
                _requestedAccountPages.remove(id);
                if (snapshot.complete ||
                    _combined.pageFor(id)?.complete != true) {
                  _combined.update(id, snapshot);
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
                final page = _combined.pageFor(id);
                if (_requestedAccountPages.contains(id) ||
                    page != null && page.limited && page.searchId != 0) {
                  failed(
                    const ChatFailure(
                      'Search ended before the next page arrived. Refresh search to try again.',
                    ),
                  );
                }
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
    final visible = _combined.visible(_visibleResults);
    final cutoff = visible.matches.length == _visibleResults
        ? (visible.owners.last, visible.matches.last)
        : null;
    // Fill a source's next page only if it could change the combined cutoff.
    for (final entry in _combined.entries) {
      final snapshot = entry.value.snapshot;
      if (_pendingAccounts.isNotEmpty ||
          !snapshot.complete ||
          !snapshot.limited ||
          snapshot.searchId == 0 ||
          _requestedAccountPages.contains(entry.key) ||
          _accountErrors.containsKey(entry.key)) {
        continue;
      }
      final tail = entry.value.tail;
      if (cutoff != null &&
          tail != null &&
          _combined.compare((entry.key, tail), cutoff) >= 0) {
        continue;
      }
      final backend = _owners[entry.key];
      if (backend is! PagedCachedSearchBackend) continue;
      _requestedAccountPages.add(entry.key);
      final run = _accountRuns[entry.key];
      unawaited(
        Future.sync(
          () => backend.nextCachedSearchPage(snapshot.searchId),
        ).catchError((Object error) {
          if (!mounted ||
              generation != _generation ||
              !identical(_accountRuns[entry.key], run)) {
            return;
          }
          _requestedAccountPages.remove(entry.key);
          _accountErrors[entry.key] =
              '${_label(entry.key)}: ${error is ChatFailure ? error.message : 'Could not load more matches.'}';
          _publishAccounts(generation);
        }),
      );
    }
    // Keep the current page size while fetching its continuation, but apply
    // removals and invalidations immediately so a stale row cannot be opened.
    final previousCount = _snapshot?.results.length ?? 0;
    final waiting = _requestedAccountPages.isNotEmpty;
    final holdPage =
        waiting && previousCount > 0 && previousCount < visible.matches.length;
    final rows = holdPage
        ? visible.matches.take(previousCount).toList()
        : visible.matches;
    _resultAccounts = visible.owners;
    var events = 0, rooms = 0, pending = 0;
    var more = _combined.length > rows.length;
    for (final entry in _combined.entries) {
      final page = entry.value.snapshot;
      events += page.scannedEvents;
      rooms += page.scannedRooms;
      pending += page.pendingEvents;
      more |=
          page.limited &&
          page.searchId != 0 &&
          !_accountErrors.containsKey(entry.key) &&
          _owners[entry.key] is PagedCachedSearchBackend;
    }
    setState(() {
      _searching = _pendingAccounts.isNotEmpty;
      _loadingMore = waiting;
      _error = _accountErrors.isEmpty ? null : _accountErrors.values.join('\n');
      _snapshot = CachedSearchSnapshot(
        results: rows,
        scannedEvents: events,
        scannedRooms: rooms,
        pendingEvents: pending,
        complete: !_searching,
        limited: !_searching && more,
      );
    });
    _checkNextPage();
  }

  void _invalidateResults() {
    _generation++;
    unawaited(_subscription?.cancel());
    _subscription = null;
    _singlePage = null;
    _singlePageRows = null;
    setState(() {
      _snapshot = null;
      _stale = false;
      _loadingMore = false;
      _searching = false;
      _error =
          'Message history changed. Refresh search to see current results.';
    });
  }

  CachedSearchSnapshot _mergeSinglePage(CachedSearchSnapshot incoming) {
    // Filter each incoming page once, before retaining rows. Keep the native
    // cursor even if this room page contained only matches from other threads.
    if (widget.threadRoot case final root?) {
      incoming = CachedSearchSnapshot(
        results: [
          for (final hit in incoming.results)
            if (hit.eventId == root || hit.threadRoot == root) hit,
        ],
        scannedEvents: incoming.scannedEvents,
        scannedRooms: incoming.scannedRooms,
        complete: incoming.complete,
        limited: incoming.limited,
        searchId: incoming.searchId,
        page: incoming.page,
        pendingEvents: incoming.pendingEvents,
      );
    }
    final previous = _singlePage;
    if (previous == null ||
        incoming.searchId == 0 ||
        incoming.page == 0 ||
        previous.searchId != incoming.searchId) {
      _singlePageRows = null;
      return incoming;
    }
    if (incoming.page <= previous.page) return previous;
    // Own the cumulative list in this dialog. SDK page lists can be immutable.
    final rows = _singlePageRows ??= List.of(previous.results);
    rows.addAll(incoming.results);
    return CachedSearchSnapshot(
      results: rows,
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
    final snapshot = _singlePage;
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
          _snapshot = _singlePage;
          _error = error is ChatFailure
              ? error.message
              : 'Could not load more matches.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final compact = widget.conversationOnly;
    final sheet = compact && isMobilePlatform(GlassTheme.platformOf(context));
    const maxSheetHeight = 560.0;
    // Once even the minimum tap targets fill the sheet, use the ordinary
    // lazy viewport. Short result lists can size the sheet to their content.
    final fitContents =
        sheet &&
        (_snapshot?.results.length ?? 0) * kMinInteractiveDimensionCupertino <
            maxSheetHeight;
    final historyActions =
        _historyPaused ||
        _loadingHistory ||
        const DesktopServices().filesAvailable;
    final scope = widget.threadRoot == null ? 'room' : 'thread';
    final snapshot = _snapshot;
    final matchCount = compact && snapshot != null && snapshot.complete
        ? '${snapshot.results.length} ${snapshot.results.length == 1 ? 'match' : 'matches'}${snapshot.limited ? ' so far' : ''}'
        : null;
    void sort(bool oldest) {
      if (oldest == _combined.oldestFirst) return;
      _combined = CombinedSearchResults(oldestFirst: oldest);
      _changed(_input.text, immediate: true);
    }

    void changeQuery(String input) {
      if (input.trim() != _query) _changed(input);
    }

    void submitQuery(String input) {
      if (_debounce?.isActive == true) _changed(input, immediate: true);
    }

    final content = SizedBox(
      width: compact ? null : 620,
      height: compact ? null : (_canLoadRoomHistory ? 570 : 470),
      child: Column(
        mainAxisSize: sheet ? MainAxisSize.min : MainAxisSize.max,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (sheet)
            MobileSheetHeader(
              closeLabel: 'Close search',
              closeAtEnd: true,
              child: CupertinoTextField(
                key: const ValueKey('cached-search-query'),
                controller: _input,
                autofocus: true,
                autocorrect: false,
                style: BloatTheme.of(context).text.body.copyWith(fontSize: 16),
                placeholderStyle: BloatTheme.of(context).text.body.copyWith(
                  fontSize: 16,
                  color: BloatTheme.of(context).colors.secondaryText,
                ),
                maxLength: 256,
                textInputAction: TextInputAction.search,
                clearButtonMode: OverlayVisibilityMode.editing,
                padding: const EdgeInsets.symmetric(
                  vertical: 10,
                  horizontal: 8,
                ),
                prefix: Padding(
                  padding: const EdgeInsetsDirectional.only(start: 10),
                  child: Icon(
                    CupertinoIcons.search,
                    size: 17,
                    color: BloatTheme.of(context).colors.secondaryText,
                  ),
                ),
                decoration: BoxDecoration(
                  color: CupertinoDynamicColor.resolve(
                    CupertinoColors.tertiarySystemFill,
                    context,
                  ),
                  borderRadius: BorderRadius.circular(12),
                ),
                placeholder: 'Search this $scope…',
                onChanged: changeQuery,
                onSubmitted: submitQuery,
              ),
            )
          else
            BloatTextField(
              key: const ValueKey('cached-search-query'),
              controller: _input,
              autofocus: true,
              maxLength: 256,
              padding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              placeholder: compact || _canLoadRoomHistory
                  ? 'Search this $scope…'
                  : 'Search cached messages…',
              leading: BloatSymbolIcon(BloatSymbol.search, size: 16),
              onChanged: changeQuery,
              onSubmitted: submitQuery,
            ),
          SizedBox(height: sheet ? 2 : 10),
          Flexible(
            fit: fitContents ? FlexFit.loose : FlexFit.tight,
            child: ConstrainedBox(
              // Keep the query still while replacing results after an edit or sort.
              constraints: BoxConstraints(
                minHeight: sheet && _searching && snapshot == null
                    ? _previousViewportHeight
                    : 0,
              ),
              child: CustomScrollView(
                shrinkWrap: fitContents,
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
                                    widget
                                        .navigation!
                                        .accounts
                                        .isNotEmpty)) ...[
                          BloatMenuButton<String>(
                            key: const ValueKey('search-account'),
                            tooltip: 'Search account',
                            icon: Text(
                              _allAccounts
                                  ? 'All accounts'
                                  : _label(_accountId),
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
                        if (!compact && !_allAccounts && _room != null)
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
                        if (compact)
                          OverflowBar(
                            alignment: MainAxisAlignment.spaceBetween,
                            children: [
                              CupertinoButton(
                                key: const ValueKey('search-order'),
                                padding: EdgeInsets.zero,
                                onPressed: () => sort(!_combined.oldestFirst),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(
                                      CupertinoIcons.arrow_up_arrow_down,
                                      size: 15,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      _combined.oldestFirst
                                          ? 'Oldest first'
                                          : 'Newest first',
                                      style: BloatTheme.of(context).text.small,
                                    ),
                                  ],
                                ),
                              ),
                              if (sheet && matchCount != null)
                                Text(
                                  matchCount,
                                  key: const ValueKey('cached-search-coverage'),
                                  style: BloatTheme.of(context).text.small,
                                ),
                            ],
                          )
                        else ...[
                          const SizedBox(height: 10),
                          BloatMenuButton<bool>(
                            key: const ValueKey('search-order'),
                            tooltip: 'Sort results',
                            itemBuilder: (_) => [
                              for (final (oldest, label) in const [
                                (false, 'Newest first'),
                                (true, 'Oldest first'),
                              ])
                                BloatMenuItem(
                                  value: oldest,
                                  searchLabel: label,
                                  child: Semantics(
                                    selected: oldest == _combined.oldestFirst,
                                    child: Row(
                                      children: [
                                        Expanded(child: Text(label)),
                                        if (oldest == _combined.oldestFirst)
                                          const Icon(
                                            CupertinoIcons.check_mark,
                                            size: 14,
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                            ],
                            onSelected: sort,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _combined.oldestFirst
                                      ? 'Oldest first'
                                      : 'Newest first',
                                ),
                                const SizedBox(width: 5),
                                const Icon(
                                  CupertinoIcons.chevron_up_chevron_down,
                                  size: 12,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            _canLoadRoomHistory
                                ? 'Search stays on this device. Older messages are fetched automatically from this room.'
                                : 'Search stays on this device and covers cached text. Older history and messages without keys may be missing.',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ],
                        if (!sheet) const SizedBox(height: 8),
                        if (_canLoadRoomHistory) ...[
                          if (historyActions)
                            Wrap(
                              spacing: 10,
                              runSpacing: 6,
                              children: [
                                if (_historyPaused)
                                  BloatSecondaryButton(
                                    onPressed: _loadHistory,
                                    child: const Text('Resume history search'),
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
                          if (_loadingHistory || _historyMessage != null) ...[
                            if (historyActions) const SizedBox(height: 6),
                            Text(
                              _loadingHistory
                                  ? 'Loading older history… ${_checkedEvents + (_historyProgress?.events ?? 0)} events checked'
                                  : _historyMessage!,
                              style: BloatTheme.of(context).text.small,
                            ),
                          ],
                          if (!sheet ||
                              historyActions ||
                              _historyMessage != null)
                            const SizedBox(height: 10),
                        ],
                        if (widget.navigation?.archiveError
                            case final warning?) ...[
                          Text(warning),
                          if (widget.navigation?.discardDamagedArchives
                              case final discard?)
                            BloatTextButton(
                              onPressed: () async {
                                final confirmed = await showBloatDialog<bool>(
                                  context: context,
                                  builder: (context) => BloatDialog(
                                    title: const Text(
                                      'Delete unreadable sign-in backups?',
                                    ),
                                    content: const Text(
                                      'These saved credentials may contain the only key to the affected local history. Deleting them is permanent.',
                                    ),
                                    actions: [
                                      BloatTextButton(
                                        onPressed: () =>
                                            Navigator.pop(context, false),
                                        child: const Text('Cancel'),
                                      ),
                                      BloatButton(
                                        onPressed: () =>
                                            Navigator.pop(context, true),
                                        child: const Text('Delete backups'),
                                      ),
                                    ],
                                  ),
                                );
                                if (confirmed != true) return;
                                try {
                                  await discard();
                                } catch (_) {
                                  if (context.mounted) {
                                    showBloatNotice(
                                      context,
                                      'Could not clear the backups. Unlock secure storage and retry.',
                                    );
                                  }
                                }
                              },
                              child: const Text(
                                'Delete unreadable sign-in backups…',
                              ),
                            ),
                          if (widget.navigation?.retryArchives != null)
                            BloatTextButton(
                              onPressed: widget.navigation?.retryArchives,
                              child: const Text('Retry archives'),
                            ),
                        ],
                        // Only before there are results to show: a row
                        // inserted above them made the list jump on every
                        // refresh while older history loaded.
                        if (_searching && _snapshot?.complete != true)
                          const BloatProgress(),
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
                            onPressed: _retrySearch,
                            child: const Text('Retry search'),
                          ),
                        if (!_searching && _error == null && _snapshot == null)
                          Padding(
                            padding: EdgeInsets.symmetric(
                              vertical: sheet ? 4 : 20,
                            ),
                            child: const Text(
                              'Type at least two characters to search.',
                            ),
                          ),
                        if (snapshot != null && !(sheet && matchCount != null))
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Text(
                              matchCount ??
                                  (snapshot.complete
                                      ? '${snapshot.results.length} ${snapshot.results.length == 1 ? 'match' : 'matches'} loaded · ${snapshot.scannedRooms} ${snapshot.scannedRooms == 1 ? 'room' : 'rooms'} searched · ${snapshot.scannedEvents} indexed messages on device'
                                      : _allAccounts &&
                                            snapshot.results.isNotEmpty
                                      ? '${snapshot.results.length} matches so far · searching ${_pendingAccounts.length} more ${_pendingAccounts.length == 1 ? "account" : "accounts"}'
                                      : 'Preparing local search: ${snapshot.scannedEvents} indexed · ${snapshot.pendingEvents} stored changes remaining'),
                              key: const ValueKey('cached-search-coverage'),
                              style: BloatTheme.of(context).text.small,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (!_loadingMore &&
                      _snapshot?.complete == true &&
                      _snapshot?.results.isEmpty == true &&
                      !(widget.threadRoot != null &&
                          _snapshot!.limited &&
                          _snapshot!.searchId != 0 &&
                          _backend is PagedCachedSearchBackend))
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.symmetric(vertical: sheet ? 4 : 20),
                        child: Text(_emptyMessage),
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
                          padding: sheet ? EdgeInsets.zero : null,
                          onPressed: () {
                            if (_stale) return;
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
                            padding: EdgeInsets.symmetric(
                              vertical: sheet ? 12 : 8,
                            ),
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
                                        compact
                                            ? match.senderId
                                            : '${match.roomName} · ${match.senderId}',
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
                                DefaultTextStyle.merge(
                                  style: sheet
                                      ? BloatTheme.of(context).text.body
                                            .copyWith(
                                              fontSize: 16,
                                              fontWeight: FontWeight.normal,
                                            )
                                      : null,
                                  child: _SearchExcerpt(
                                    body: match.body,
                                    query: _query,
                                  ),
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
                        onPressed: _loadingMore || _searching
                            ? null
                            : _loadMore,
                        child: Text(
                          _loadingMore
                              ? 'Loading matches…'
                              : 'Load more matches',
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
    if (sheet) {
      return AnimatedSize(
        alignment: Alignment.bottomCenter,
        duration: GlassTheme.reduceMotionOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        child: MobileSheetSurface(
          width: 560,
          height: fitContents ? null : maxSheetHeight,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: maxSheetHeight),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              child: content,
            ),
          ),
        ),
      );
    }
    if (compact) {
      return Padding(
        padding: const EdgeInsets.all(8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 490, maxHeight: 560),
          child: GlassSurface(
            borderRadius: BorderRadius.circular(20),
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Semantics(
                        namesRoute: true,
                        header: true,
                        child: Text(
                          'Search $scope',
                          style: BloatTheme.of(context).text.heading,
                        ),
                      ),
                    ),
                    CupertinoButton(
                      padding: EdgeInsets.zero,
                      onPressed: () => Navigator.pop(context),
                      child: const Icon(
                        CupertinoIcons.xmark,
                        size: 18,
                        semanticLabel: 'Close search',
                      ),
                    ),
                  ],
                ),
                Expanded(child: content),
              ],
            ),
          ),
        ),
      );
    }
    return BloatDialog(
      title: const Text('Search messages'),
      content: content,
      actions: [
        if (_snapshot?.complete == true)
          BloatTextButton(
            onPressed: () {
              if (_canLoadRoomHistory &&
                  _historyProgress?.reachedStart == true) {
                _clearHistory();
              }
              _changed(_input.text);
            },
            child: const Text('Refresh results'),
          ),
        BloatTextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    );
  }
}

// Formatting a long paste can scan its entire body. Keep the excerpt for
// the lifetime of its visible row across indexing and pagination updates.
class _SearchExcerpt extends StatefulWidget {
  const _SearchExcerpt({required this.body, required this.query});
  final String body, query;

  @override
  State<_SearchExcerpt> createState() => _SearchExcerptState();
}

class _SearchExcerptState extends State<_SearchExcerpt> {
  late String excerpt = searchMatchExcerpt(widget.body, widget.query);

  @override
  void didUpdateWidget(_SearchExcerpt oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.body != widget.body || oldWidget.query != widget.query) {
      excerpt = searchMatchExcerpt(widget.body, widget.query);
    }
  }

  @override
  Widget build(BuildContext context) => Text(
    excerpt,
    textAlign: TextAlign.left,
    maxLines: 3,
    overflow: TextOverflow.ellipsis,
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
