import 'package:bloat_matrix/bloat_matrix.dart' as matrix;

import 'history_backend.dart';
import 'models.dart';
import 'native_model_adapters.dart';

mixin NativeHistory implements HistoryBackend {
  matrix.ChatSession get historySession;

  @override
  Stream<HistoryProgress> loadHistory(String roomId, {int pageLimit = 10}) =>
      mapCoreErrors(
        historySession
            .loadHistory(roomId, pageLimit: pageLimit)
            .map(
              (value) => HistoryProgress(
                pages: value.pages,
                events: value.events,
                reachedStart: value.reachedStart,
                finished: value.finished,
              ),
            ),
      );

  @override
  Stream<HistoryExportBatch> exportCachedHistory(String roomId) =>
      mapCoreErrors(
        historySession
            .exportCachedHistory(roomId)
            .map(
              (value) => HistoryExportBatch(
                messages: value.messages
                    .map(
                      (message) => HistoryMessage(
                        eventId: message.eventId,
                        senderId: message.senderId,
                        body: message.body,
                        timestamp: isKnownMatrixTimestamp(message.timestampMs)
                            ? matrixTimestamp(message.timestampMs)
                            : null,
                      ),
                    )
                    .toList(growable: false),
                scannedEvents: value.scannedEvents,
                finished: value.finished,
                limited: value.limited,
              ),
            ),
      );
}
