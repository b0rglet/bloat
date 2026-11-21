part of 'client.dart';

/// A local SDK store with no authenticated Matrix client or network operations.
class HistoryArchive extends NativeHandle {
  HistoryArchive._(super.id);
  static Future<HistoryArchive> open({
    required String dataPath,
    required String storeSecret,
    required String userId,
    required String deviceId,
  }) => NativeTransport.instance.call(
    208,
    0,
    WireWriter()
      ..string(dataPath)
      ..string(storeSecret)
      ..string(userId)
      ..string(deviceId),
    (r) => HistoryArchive._(r.u64()),
  );
  Stream<CachedSearchBatch> search(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) => isReleased(this)
      ? Stream.error(released)
      : NativeTransport.instance.watch(
          209,
          handleId(this),
          WireWriter()
            ..string(query)
            ..optionalString(roomId)
            ..boolean(oldestFirst),
          readCachedSearchBatch,
          owner: this,
        );
  Future<void> nextPage(int id) => isReleased(this)
      ? Future.error(released)
      : NativeTransport.instance.call(
          210,
          handleId(this),
          WireWriter()..u32(id),
          (_) {},
          owner: this,
        );
  Future<List<CachedSearchResult>> context(
    String room,
    String event, {
    String? threadRoot,
  }) => isReleased(this)
      ? Future.error(released)
      : NativeTransport.instance.call(
          211,
          handleId(this),
          WireWriter()
            ..string(room)
            ..string(event)
            ..optionalString(threadRoot),
          (r) => r.list(() => readCachedSearchResult(r)),
          owner: this,
        );
}
