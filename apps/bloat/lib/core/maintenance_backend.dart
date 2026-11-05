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

abstract interface class MaintenanceBackend {
  Future<MediaStorageInfo> mediaStorageUsage();
  Future<MediaStorageInfo> clearDownloadedMedia();
  Future<List<AccountDeviceInfo>> accountDevices();

  /// True means the server requires a password before it will remove the device.
  Future<bool> removeAccountDevice(String id, {String? password});
}

class CachedMessageMatch {
  const CachedMessageMatch({
    this.authenticity = MessageAuthenticity.unknown,
    this.timestampKnown = true,
    required this.roomId,
    required this.roomName,
    required this.eventId,
    required this.senderId,
    required this.body,
    required this.timestamp,
  });
  final MessageAuthenticity authenticity;
  final bool timestampKnown;
  final String roomId, roomName, eventId, senderId, body;
  final DateTime timestamp;
}

class CachedSearchSnapshot {
  const CachedSearchSnapshot({
    required this.results,
    required this.scannedEvents,
    required this.scannedRooms,
    required this.complete,
    required this.limited,
  });
  final List<CachedMessageMatch> results;
  final int scannedEvents, scannedRooms;
  final bool complete, limited;
}

abstract interface class CachedSearchBackend {
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
  });
}
