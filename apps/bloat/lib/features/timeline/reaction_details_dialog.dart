import 'dart:async';

import '../../app/glass_widgets.dart';
import '../../app/native_widgets.dart';
import '../../core/models.dart';
import '../../core/reaction_details_backend.dart';

class ReactionDetailsDialog extends StatefulWidget {
  const ReactionDetailsDialog({
    super.key,
    required this.backend,
    required this.roomId,
    required this.rowId,
  });
  final ReactionDetailsBackend backend;
  final String roomId, rowId;

  @override
  State<ReactionDetailsDialog> createState() => _ReactionDetailsDialogState();
}

class _ReactionDetailsDialogState extends State<ReactionDetailsDialog> {
  final _cursors = <String?>[null];
  ReactionDetailsPage? _details;
  int _page = 0;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load(0));
  }

  Future<void> _load(int page) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final details = await widget.backend.reactionDetails(
        widget.roomId,
        widget.rowId,
        from: _cursors[page],
      );
      if (!mounted) return;
      setState(() {
        _details = details;
        _page = page;
        _cursors.removeRange(page + 1, _cursors.length);
        if (details.nextCursor case final cursor?) _cursors.add(cursor);
      });
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is ChatFailure
              ? error.message
              : 'Could not load reactions. Try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => BloatDialog(
    title: const Text('Reactions'),
    content: SizedBox(
      width: 460,
      height: 360,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_details case final details?)
            Text(
              '${details.total} reactions${_cursors.length > 1 ? ' · page ${_page + 1}' : ''}',
            ),
          if (_loading) const BloatProgress(),
          if (_error case final error?)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                error,
                style: TextStyle(color: BloatTheme.of(context).colors.error),
              ),
            ),
          Expanded(
            child: ListView.builder(
              itemCount: _details?.participants.length ?? 0,
              itemBuilder: (context, index) {
                final participant = _details!.participants[index];
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 120),
                        child: Text(participant.key),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: BloatSelectableText(participant.senderId),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          if (_cursors.length > 1)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                BloatTextButton(
                  onPressed: _loading || _page == 0
                      ? null
                      : () => _load(_page - 1),
                  child: const Text('Previous'),
                ),
                BloatTextButton(
                  onPressed: _loading || _page + 1 >= _cursors.length
                      ? null
                      : () => _load(_page + 1),
                  child: const Text('Next'),
                ),
              ],
            ),
        ],
      ),
    ),
    actions: [
      BloatTextButton(
        onPressed: _loading ? null : () => _load(0),
        child: const Text('Refresh'),
      ),
      BloatTextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Done'),
      ),
    ],
  );
}
