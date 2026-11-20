import 'models.dart';

enum RoomListFilter {
  all('All conversations'),
  unread('Unread'),
  mentions('Mentions'),
  favourites('Favourites');

  const RoomListFilter(this.label);
  final String label;

  bool includes(ChatRoom room) => switch (this) {
    all => true,
    unread =>
      room.unreadCount > 0 ||
          room.mentionCount > 0 ||
          room.markedUnread ||
          room.unreadThreads.isNotEmpty,
    mentions =>
      room.mentionCount > 0 ||
          room.unreadThreads.any((thread) => thread.mentions > 0),
    favourites => room.favourite,
  };

  bool get includesInvitations => this == all || this == unread;
}

int compareRecentActivity(ChatRoom a, ChatRoom b) {
  final byTime = (b.latestActivityMs ?? -1).compareTo(a.latestActivityMs ?? -1);
  if (byTime != 0) return byTime;
  final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
  return byName != 0 ? byName : a.id.compareTo(b.id);
}

int compareRoomFavourites(ChatRoom a, ChatRoom b) {
  if (a.favourite != b.favourite) return a.favourite ? -1 : 1;
  return a.name.toLowerCase().compareTo(b.name.toLowerCase());
}

/// Promote favourites without changing the backend's order in either group.
List<T> favouritesFirst<T>(
  Iterable<T> entries, {
  required bool Function(T) isFavourite,
}) {
  final favourites = <T>[], remaining = <T>[];
  for (final entry in entries) {
    (isFavourite(entry) ? favourites : remaining).add(entry);
  }
  return favourites..addAll(remaining);
}
