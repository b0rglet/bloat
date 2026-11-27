part of 'client.dart';

class HistoryProgress {
  const HistoryProgress({
    required this.pages,
    required this.events,
    required this.reachedStart,
    required this.finished,
  });
  final int pages, events;
  final bool reachedStart, finished;
}

class HistoryMessage {
  const HistoryMessage({
    required this.eventId,
    required this.senderId,
    required this.body,
    required this.timestampMs,
  });
  final String eventId, senderId, body;
  final int timestampMs;
}

class HistoryExportBatch {
  const HistoryExportBatch({
    required this.messages,
    required this.scannedEvents,
    required this.finished,
    required this.limited,
  });
  final List<HistoryMessage> messages;
  final int scannedEvents;
  final bool finished, limited;
}

extension HistoryOperations on ChatSession {
  Stream<HistoryProgress> loadHistory(String roomId, {int pageLimit = 10}) =>
      _watch(
        160,
        WireWriter()
          ..string(roomId)
          ..u32(pageLimit),
        readHistoryProgressRecord,
      );

  Stream<HistoryExportBatch> exportCachedHistory(String roomId) =>
      _watch(161, WireWriter()..string(roomId), readHistoryExportBatchRecord);
}
