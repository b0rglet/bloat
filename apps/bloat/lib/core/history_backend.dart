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
    required this.timestamp,
  });
  final String eventId, senderId, body;
  final DateTime? timestamp;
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

abstract interface class HistoryBackend {
  Stream<HistoryProgress> loadHistory(String roomId, {int pageLimit = 10});
  Stream<HistoryExportBatch> exportCachedHistory(String roomId);
}
