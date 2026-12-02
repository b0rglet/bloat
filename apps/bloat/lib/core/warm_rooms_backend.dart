/// A backend that can keep more rooms' live history loaded.
abstract interface class WarmRoomsBackend {
  /// Keeps up to [rooms] rooms' live history loaded, most recently used
  /// first, so returning to one shows the messages already paged in at once.
  /// Between 1 and 64.
  Future<void> setWarmRooms(int rooms);
}
