/// Poll commands use opaque timeline row handles; the SDK owns votes and totals.
abstract interface class PollBackend {
  Future<void> createPoll(
    String roomId,
    String question,
    List<String> answers, {
    int maxSelections = 1,
    bool hideResults = false,
    String? threadRootId,
  });

  /// Empty answers withdraw the current user's vote.
  Future<void> votePoll(String roomId, String messageId, List<String> answers);
  Future<void> endPoll(String roomId, String messageId);
}
