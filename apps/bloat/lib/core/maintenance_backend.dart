import 'models.dart';

/// UI models deliberately contain no SDK objects or raw Matrix events.
class MediaStorageInfo {
  const MediaStorageInfo({required this.bytes, required this.known});
  final int bytes;
  final bool known;
}

class AccountDeviceInfo {
  const AccountDeviceInfo({
    required this.id,
    required this.name,
    required this.current,
    required this.trust,
    this.lastSeen,
    this.lastSeenIp,
  });
  final String id, name, trust;
  final bool current;
  final DateTime? lastSeen;
  final String? lastSeenIp;
}

class AccountDevicePage {
  const AccountDevicePage({
    required this.devices,
    required this.total,
    this.nextCursor,
  });
  final List<AccountDeviceInfo> devices;
  final int total;
  final String? nextCursor;
}

abstract interface class PagedDevicesBackend {
  Future<AccountDevicePage> accountDevicesPage({String? from});
}

abstract interface class MaintenanceBackend {
  Future<MediaStorageInfo> mediaStorageUsage();
  Future<MediaStorageInfo> clearDownloadedMedia();
  Future<List<AccountDeviceInfo>> accountDevices();

  /// Null means removal completed without a password. Otherwise the caller
  /// owns the returned attempt until submission, cancellation or disposal.
  Future<DeviceRemovalAttempt?> beginDeviceRemoval(String id);
}

/// One device-removal challenge, with protocol state kept inside the backend.
abstract interface class DeviceRemovalAttempt {
  Future<void> submitPassword(String password);

  /// Release this attempt, including an abandoned password prompt. Idempotent.
  void dispose();
}

class CachedMessageMatch {
  const CachedMessageMatch({
    this.orderKey = 0,
    this.threadRoot,
    this.authenticity = MessageAuthenticity.unknown,
    this.timestampKnown = true,
    this.sortTimestampMs,
    required this.roomId,
    required this.roomName,
    required this.eventId,
    required this.senderId,
    required this.body,
    required this.timestamp,
  });
  final MessageAuthenticity authenticity;
  final int orderKey;
  final bool timestampKnown;
  // Preserve native chronological order even when an invalid display date is
  // represented as "Unknown message time" by the UI.
  final int? sortTimestampMs;
  int get chronologicalOrder =>
      sortTimestampMs ?? timestamp.millisecondsSinceEpoch;
  final String roomId, roomName, eventId, senderId, body;
  final String? threadRoot;
  final DateTime timestamp;
}

class CachedSearchSnapshot {
  const CachedSearchSnapshot({
    required this.results,
    required this.scannedEvents,
    required this.scannedRooms,
    required this.complete,
    required this.limited,
    this.searchId = 0,
    this.page = 0,
    this.pendingEvents = 0,
    this.invalidated = false,
  });
  final List<CachedMessageMatch> results;
  final int scannedEvents, scannedRooms;
  final bool complete, limited;
  final int searchId, page, pendingEvents;
  final bool invalidated;
}

abstract interface class ArchivedHistoryBackend
    implements PagedCachedSearchBackend {
  String get storeId;
  String get userId;
  String get deviceId;
  Future<List<CachedMessageMatch>> contextFor(CachedMessageMatch match);
  void dispose();
}

enum SearchIndexStatus { ready, indexing, retrying }

abstract interface class SearchIndexStatusBackend {
  Stream<SearchIndexStatus> watchSearchIndex();
}

abstract interface class CachedSearchBackend {
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  });
}

abstract interface class ThreadCachedSearchBackend {
  Stream<CachedSearchSnapshot> searchCachedThread(
    String query,
    String room,
    String root, {
    bool oldestFirst = false,
  });
}

/// A demand-paged immutable result snapshot, released by stream cancellation.
abstract interface class PagedCachedSearchBackend
    implements CachedSearchBackend {
  Future<void> nextCachedSearchPage(int searchId);
}
