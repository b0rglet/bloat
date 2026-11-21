import 'dart:typed_data';

import 'models.dart';

class MediaHistoryPage {
  const MediaHistoryPage({
    required this.items,
    this.nextBatch,
    required this.scanned,
    this.missingKeys = 0,
    this.skippedItems = 0,
  });
  final List<ChatMessage> items;
  final String? nextBatch;
  final int scanned, missingKeys, skippedItems;
}

abstract interface class MediaHistoryBackend {
  Future<MediaHistoryPage> roomMedia(String roomId, {String? from});
}

abstract interface class MediaBackend {
  Future<void> sendAttachment(
    String roomId,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  });
  Future<Uint8List> downloadAttachment(String roomId, String messageId);
}

/// Bounded transfer API; file size is independent from preview memory limits.
abstract interface class MediaTransferBackend {
  Future<void> sendAttachmentStream(
    String roomId,
    String name,
    String mime,
    int size,
    Stream<Uint8List> chunks, {
    String? threadRoot,
    String? caption,
  });
  Stream<Uint8List> downloadAttachmentStream(
    String roomId,
    String messageId,
    String contentRevision,
  );
}

abstract interface class ImageThumbnailBackend {
  Future<Uint8List?> replyImageThumbnail(
    String roomId,
    String eventId,
    String revision,
  );
}

/// Production downloads bind the visible attachment revision to its bytes.
abstract interface class RevisionedMediaBackend {
  Future<Uint8List> downloadAttachmentRevision(
    String roomId,
    String messageId,
    String contentRevision,
  );
}

Future<Uint8List> downloadMessageAttachment(
  MediaBackend backend,
  String roomId,
  ChatMessage message, {
  bool eventId = false,
}) => backend is RevisionedMediaBackend
    ? (backend as RevisionedMediaBackend).downloadAttachmentRevision(
        roomId,
        eventId ? message.eventId! : message.id,
        message.attachment!.contentRevision,
      )
    : backend.downloadAttachment(
        roomId,
        eventId ? message.eventId! : message.id,
      );

abstract interface class ThreadMediaBackend {
  Future<void> sendThreadAttachment(
    String roomId,
    String rootEventId,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  });
}
