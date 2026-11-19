class ReactionParticipant {
  const ReactionParticipant({required this.key, required this.senderId});
  final String key, senderId;
}

class ReactionDetailsPage {
  const ReactionDetailsPage({
    required this.participants,
    required this.total,
    this.nextCursor,
  });
  final List<ReactionParticipant> participants;
  final int total;
  final String? nextCursor;
}

abstract interface class ReactionDetailsBackend {
  Future<ReactionDetailsPage> reactionDetails(
    String roomId,
    String rowId, {
    String? from,
  });
}
