import 'dart:collection';

import '../../core/maintenance_backend.dart';

typedef AccountSearchHit = (String, CachedMessageMatch);
typedef AccountSearchSource = ({
  CachedSearchSnapshot snapshot,
  CachedMessageMatch? tail,
});
typedef VisibleSearchMatches = ({
  List<String> owners,
  List<CachedMessageMatch> matches,
});

/// Combines independently paged device searches in timeline order. Progress
/// updates change coverage without rebuilding the visible rows.
class CombinedSearchResults {
  CombinedSearchResults({this.oldestFirst = false});
  final bool oldestFirst;
  final _sources = <String, AccountSearchSource>{};
  late final _hits = SplayTreeSet<AccountSearchHit>(compare);
  int? _visibleLimit;
  VisibleSearchMatches _visible = (owners: const [], matches: const []);

  Iterable<MapEntry<String, AccountSearchSource>> get entries =>
      _sources.entries;
  CachedSearchSnapshot? pageFor(String owner) => _sources[owner]?.snapshot;
  int get length => _hits.length;

  int compare(AccountSearchHit a, AccountSearchHit b) {
    final byTime = b.$2.chronologicalOrder.compareTo(a.$2.chronologicalOrder);
    if (byTime != 0) return oldestFirst ? -byTime : byTime;
    final byOwner = a.$1.compareTo(b.$1);
    if (byOwner != 0) return byOwner;
    final byOrder = b.$2.orderKey.compareTo(a.$2.orderKey);
    if (byOrder != 0) return oldestFirst ? -byOrder : byOrder;
    final byEvent = a.$2.eventId.compareTo(b.$2.eventId);
    return byEvent != 0 ? byEvent : a.$2.roomId.compareTo(b.$2.roomId);
  }

  void update(String owner, CachedSearchSnapshot page) {
    final previous = _sources[owner];
    var tail = page.results.lastOrNull;
    if (previous != null &&
        page.searchId != 0 &&
        previous.snapshot.searchId == page.searchId &&
        page.page > 0) {
      if (page.page <= previous.snapshot.page) return;
      // A page filtered down to zero matches still advances the search cursor.
      tail ??= previous.tail;
    } else {
      remove(owner);
    }
    _sources[owner] = (snapshot: page, tail: tail);
    if (page.results.isEmpty) return;
    for (final match in page.results) {
      _hits.add((owner, match));
    }
    _visibleLimit = null;
  }

  void remove(String owner) {
    if (_sources.remove(owner)?.tail == null) return;
    _hits.removeWhere((hit) => hit.$1 == owner);
    _visibleLimit = null;
  }

  void clear() {
    _hits.clear();
    _sources.clear();
    _visibleLimit = null;
    _visible = (owners: const [], matches: const []);
  }

  VisibleSearchMatches visible(int limit) {
    if (_visibleLimit == limit) return _visible;
    final owners = <String>[], matches = <CachedMessageMatch>[];
    for (final (owner, match) in _hits.take(limit)) {
      owners.add(owner);
      matches.add(match);
    }
    _visibleLimit = limit;
    return _visible = (owners: owners, matches: matches);
  }
}
