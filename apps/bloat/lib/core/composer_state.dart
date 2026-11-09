import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'composition_draft.dart';
import 'message_actions_backend.dart';
import 'models.dart';
import 'workspace.dart';

/// Drafts and composition intent belong to the account, across pane lifetimes.
/// Sending, permission checks and persistence stay with the controller.
class ComposerState {
  ComposerState({
    Map<String, String> drafts = const {},
    Map<String, CompositionDraft> savedCompositions = const {},
  }) : _drafts = Map.of(drafts) {
    compositions = ValueNotifier(
      Map.unmodifiable(
        savedCompositions.map((key, draft) {
          if (draft.kind == CompositionKind.edit) {
            _editDrafts[key] = draft.text;
          }
          return MapEntry(key, draft.restore());
        }),
      ),
    );
  }

  final Map<String, String> _drafts;
  final _draftIntents = <String, Object>{};
  final _editDrafts = <String, String>{};
  late final ValueNotifier<Map<String, MessageComposition>> compositions;
  // Intake ownership survives composer remounts, but is never persisted. Once
  // intake succeeds, the SDK owns the durable queued message.
  final pendingSubmissions = ValueNotifier<Map<String, Object>>(const {});

  Object? beginSubmission(String key) {
    if (pendingSubmissions.value.containsKey(key)) return null;
    final submission = Object();
    pendingSubmissions.value = {...pendingSubmissions.value, key: submission};
    return submission;
  }

  void finishSubmission(String key, Object submission) {
    if (!identical(pendingSubmissions.value[key], submission)) return;
    pendingSubmissions.value = Map.unmodifiable(
      Map.of(pendingSubmissions.value)..remove(key),
    );
  }

  Iterable<String> get draftKeys => _drafts.keys;
  Map<String, String> get drafts => Map.unmodifiable(_drafts);
  MessageComposition? compositionFor(String key) => compositions.value[key];
  String draftFor(String key) => _drafts[key] ?? '';
  // Only saved drafts need an identity; removing a draft releases it. Capturing
  // lazily also distinguishes a direct send from text first typed during it.
  Object? draftIntentFor(String key) => _drafts.containsKey(key)
      ? _draftIntents.putIfAbsent(key, Object.new)
      : null;
  String textFor(String key) =>
      compositionFor(key)?.kind == CompositionKind.edit
      ? _editDrafts[key] ?? ''
      : draftFor(key);

  Map<String, CompositionDraft> captureCompositions() => Map.unmodifiable(
    compositions.value.map(
      (key, value) =>
          MapEntry(key, CompositionDraft.capture(value, textFor(key))),
    ),
  );

  void _checkCapacity(String key) {
    if (!compositions.value.containsKey(key) &&
        compositions.value.length >= maxDrafts) {
      throw const ChatFailure(
        'Finish or cancel an existing reply or edit before starting another.',
      );
    }
  }

  void _checkComposition(String key, MessageComposition next, String text) {
    if (!CompositionDraft.acceptsTarget(next.target)) {
      throw const ChatFailure(
        'This message has an unsupported identifier and cannot be replied to or edited.',
      );
    }
    if (utf8.encode(text).length > maxDraftBytes) {
      throw const ChatFailure('This edit is too large to save locally.');
    }
    final captured = {...compositions.value, key: next}.map(
      (entryKey, value) => MapEntry(
        entryKey,
        CompositionDraft.capture(
          value,
          entryKey == key ? text : textFor(entryKey),
        ).toJson(),
      ),
    );
    if (captured.length > maxDrafts ||
        utf8.encode(jsonEncode(captured)).length > maxCompositionStorageBytes) {
      throw const ChatFailure(
        'Finish or cancel an existing reply or edit before starting another; saved composition storage is full.',
      );
    }
  }

  void beginReply(String key, ChatMessage message) {
    _checkCapacity(key);
    final next = MessageComposition(CompositionKind.reply, message);
    _checkComposition(key, next, '');
    _draftIntents.remove(key);
    _editDrafts.remove(key);
    compositions.value = {...compositions.value, key: next};
  }

  /// False means the same edit is already active; its text is left intact.
  bool beginEdit(String key, ChatMessage message) {
    _checkCapacity(key);
    if (compositionFor(key)?.kind == CompositionKind.edit &&
        compositionFor(key)?.target.id == message.id) {
      return false;
    }
    final next = MessageComposition(CompositionKind.edit, message);
    _checkComposition(key, next, message.body);
    _draftIntents.remove(key);
    _editDrafts[key] = message.body;
    compositions.value = {...compositions.value, key: next};
    return true;
  }

  bool cancel(String key) {
    if (!compositions.value.containsKey(key)) return false;
    _draftIntents.remove(key);
    _editDrafts.remove(key);
    compositions.value = Map.unmodifiable(
      Map.of(compositions.value)..remove(key),
    );
    return true;
  }

  /// Reports admission, including text equal to the already saved value.
  bool saveText(String key, String body) {
    if (compositionFor(key)?.kind != CompositionKind.edit) {
      return saveDraft(key, body);
    }
    if (utf8.encode(body).length > maxDraftBytes) return false;
    final captured = compositions.value.map(
      (entryKey, value) => MapEntry(
        entryKey,
        CompositionDraft.capture(
          value,
          entryKey == key ? body : textFor(entryKey),
        ).toJson(),
      ),
    );
    if (utf8.encode(jsonEncode(captured)).length > maxCompositionStorageBytes) {
      return false;
    }
    _editDrafts[key] = body;
    return true;
  }

  /// Reports admission, rather than whether the draft changed.
  bool saveDraft(String key, String text) {
    final next = Map.of(_drafts);
    if (text.isEmpty) {
      next.remove(key);
    } else {
      next[key] = text;
    }
    if (!draftsFit(next)) return false;
    if (text.isEmpty || draftFor(key) != text) _draftIntents.remove(key);
    if (text.isEmpty) {
      _drafts.remove(key);
    } else {
      _drafts[key] = text;
    }
    return true;
  }

  void removeDraft(String key) {
    _draftIntents.remove(key);
    _drafts.remove(key);
  }

  bool acknowledgeDraft(String key, Object? intent, String text) {
    if (draftFor(key) != text || !identical(draftIntentFor(key), intent)) {
      return false;
    }
    return saveDraft(key, '');
  }

  /// Opaque action handles belong to the timeline that loaded them. Keep the
  /// stable identity, text and user intent when that owner is replaced.
  void invalidateTarget(String key) {
    final composition = compositionFor(key);
    if (composition == null || !composition.targetLoaded) return;
    compositions.value = {
      ...compositions.value,
      key: MessageComposition(
        composition.kind,
        composition.target,
        intent: composition.intent,
        targetLoaded: false,
      ),
    };
  }

  /// An SDK echo can replace a target while the user's composition stays open.
  void rebindTarget(String key, List<ChatMessage> messages) {
    final composition = compositionFor(key);
    if (composition == null) return;
    final target = messages
        .where(
          (message) => composition.target.eventId != null
              ? message.eventId == composition.target.eventId
              : composition.target.transactionId != null
              ? message.transactionId == composition.target.transactionId
              : composition.targetLoaded && message.id == composition.target.id,
        )
        .firstOrNull;
    if (target == null) return;
    try {
      _checkComposition(
        key,
        MessageComposition(composition.kind, target),
        textFor(key),
      );
    } on ChatFailure {
      invalidateTarget(key);
      return;
    }
    if (!composition.targetLoaded ||
        target.id != composition.target.id ||
        target.eventId != composition.target.eventId ||
        target.transactionId != composition.target.transactionId ||
        target.body != composition.target.body ||
        target.kind != composition.target.kind ||
        target.canReply != composition.target.canReply ||
        target.canEdit != composition.target.canEdit) {
      compositions.value = {
        ...compositions.value,
        key: MessageComposition(
          composition.kind,
          target,
          intent: composition.intent,
        ),
      };
    }
  }

  /// Acknowledging an older send must not clear new text or a newer target.
  bool acknowledge(String key, MessageComposition submitted, String text) {
    if (!identical(submitted.intent, compositionFor(key)?.intent) ||
        textFor(key) != text) {
      return false;
    }
    if (submitted.kind == CompositionKind.reply) saveDraft(key, '');
    return cancel(key);
  }

  void dispose() {
    compositions.dispose();
    pendingSubmissions.dispose();
  }
}
