import 'dart:convert';

import 'models.dart';
import 'chat_backend.dart';
import 'persistence_bounds.dart';

/// Distinct local context; SDK calls continue to use the actual room ID.
String conversationKey(String roomId, String? root) =>
    root == null ? roomId : 'thread:${jsonEncode([roomId, root])}';

bool conversationBelongsToRoom(String key, String roomId) =>
    key == roomId || key.startsWith('thread:[${jsonEncode(roomId)},');

/// Independent timeline presentation sharing the same SDK sync, crypto and queue.
abstract interface class ConcurrentTimelineBackend {
  Future<ChatBackend> createTimelineView();
}

abstract interface class ThreadBackend {
  Stream<TimelineBatch> watchThread(
    String roomId,
    int subscriptionId,
    String rootEventId, {
    String? eventId,
  });
  Future<void> sendThreadText(String roomId, String rootEventId, String body);
  Future<void> markThreadRead(
    String roomId,
    String rootEventId,
    String eventId,
    bool public,
  );
}

class ThreadReadPosition {
  const ThreadReadPosition(this.roomId, this.rootEventId, this.eventId);
  final String roomId, rootEventId, eventId;
  List<String> toJson() => [roomId, rootEventId, eventId];
  factory ThreadReadPosition.fromJson(dynamic value) {
    if (value is! List ||
        value.length != 3 ||
        value.any((v) => v is! String || !threadIdentityBounds.accepts(v))) {
      throw const FormatException('Invalid thread read position.');
    }
    return ThreadReadPosition(
      value[0] as String,
      value[1] as String,
      value[2] as String,
    );
  }
}

enum ThreadSidebarPage { overview, thread }

enum ThreadSort {
  recentActivity('Recent activity'),
  creationDate('Creation date');

  const ThreadSort(this.label);
  final String label;

  DateTime? timeOf(ThreadOverviewEntry entry) {
    final preview =
        this == recentActivity && entry.latest?.timestampKnown == true
        ? entry.latest!
        : entry.root;
    return preview.timestampKnown ? preview.timestamp : null;
  }

  int compare(ThreadOverviewEntry a, ThreadOverviewEntry b) {
    final left = timeOf(a), right = timeOf(b);
    if (left == null && right != null) return 1;
    if (left != null && right == null) return -1;
    final byTime = left != null && right != null ? right.compareTo(left) : 0;
    return byTime != 0 ? byTime : a.root.eventId.compareTo(b.root.eventId);
  }
}

enum ConversationInspectorPage { threads, details, members, media }

class ThreadMessagePreview {
  const ThreadMessagePreview({
    this.authenticity = MessageAuthenticity.unknown,
    this.timestampKnown = true,
    required this.eventId,
    required this.senderName,
    this.senderId = '',
    required this.body,
    required this.timestamp,
    this.kind = MessageKind.text,
  });
  final MessageAuthenticity authenticity;
  final bool timestampKnown;
  final String eventId, senderId, senderName, body;
  final DateTime timestamp;
  final MessageKind kind;
  factory ThreadMessagePreview.fromMessage(ChatMessage message) =>
      ThreadMessagePreview(
        authenticity: message.authenticity,
        timestampKnown: message.timestampKnown,
        eventId: message.eventId!,
        senderId: message.senderId,
        senderName: message.senderName,
        body: message.previewBody,
        timestamp: message.timestamp,
        kind: message.kind,
      );
}

class ThreadOverviewEntry {
  const ThreadOverviewEntry({
    required this.root,
    required this.replyCount,
    this.latest,
    this.unreadCount,
    this.mentionCount,
  });
  final int? unreadCount, mentionCount;
  final ThreadMessagePreview root;
  final ThreadMessagePreview? latest;
  final int replyCount;
}

class ThreadOverviewPage {
  const ThreadOverviewPage(this.items, {this.nextBatch});
  final List<ThreadOverviewEntry> items;
  final String? nextBatch;
}

abstract interface class ThreadOverviewBackend {
  Future<ThreadOverviewPage> listThreads(String roomId, {String? from});
}
