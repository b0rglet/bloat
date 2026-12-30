import '../../core/appearance.dart';

import 'package:glass/glass.dart';

import '../../app/glass_widgets.dart';
import '../../app/mobile_sheet.dart';
import '../../app/symbols.dart';

import 'dart:async';
import 'dart:typed_data';

import '../../app/native_widgets.dart';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;

import '../../core/chat_controller.dart';
import '../../core/conversation_tools_backend.dart';
import '../../core/models.dart';
import '../../core/message_actions_backend.dart';
import '../../core/media_backend.dart';
import '../../core/room_directory_backend.dart';
import '../../core/time_command.dart';
import '../media/attachment_view.dart';
import '../../app/appearance_updates.dart';
import 'compress_images_dialog.dart';
import 'image_compression.dart';
import 'mention_query.dart';
import 'poll_dialog.dart';
import 'expression_picker.dart';
import 'markdown_editing.dart';
import 'send_button.dart';
import 'slash_commands.dart';
import '../../platform/desktop_services.dart';
import '../../platform/desktop_shortcuts.dart';
import '../../platform/mobile_platform.dart';

class MessageComposer extends StatefulWidget {
  const MessageComposer({
    super.key,
    required this.controller,
    required this.room,
    this.desktop = const DesktopServices(),
    this.draftKey,
    this.threadRootId,
    this.active = true,
    this.focusRequests,
  });
  final ChatController controller;
  final ChatRoom room;
  final DesktopServices desktop;
  final String? draftKey, threadRootId;
  final bool active;
  final Listenable? focusRequests;

  @override
  State<MessageComposer> createState() => _MessageComposerState();
}

class _MessageComposerState extends State<MessageComposer> {
  late final TextEditingController _text;
  final _focus = FocusNode();
  String get _draftKey => widget.draftKey ?? widget.room.id;
  Timer? _mentionTimer;
  int _mentionGeneration = 0, _mentionIndex = 0;
  MentionQuery? _query;
  List<RoomPerson> _suggestions = const [];
  String? _mentionError;
  int _commandIndex = 0;
  String? _commandsDismissedFor;

  /// Suggested members complete a command's argument, not a mention.
  bool _personForCommand = false;
  StreamSubscription<List<String>>? _typing;
  Timer? _typingExpiry;
  int _typingGeneration = 0;
  late bool _showTyping;
  List<String> _typists = const [];
  String _previousText = '';
  void _watchTypists() {
    final generation = ++_typingGeneration;
    final previous = _typing;
    _typing = null;
    unawaited(previous?.cancel());
    _typingExpiry?.cancel();
    _typists = const [];
    final source = widget.controller.accountBackend;
    _showTyping = widget.controller.typingPreferences.value.show;
    if (widget.active && _showTyping && source is ConversationToolsBackend) {
      _typing = (source as ConversationToolsBackend)
          .watchTyping(widget.room.id)
          .listen(
            (ids) {
              if (!mounted || generation != _typingGeneration) return;
              _typingExpiry?.cancel();
              setState(() => _typists = ids);
              if (ids.isNotEmpty) {
                _typingExpiry = Timer(const Duration(seconds: 30), () {
                  if (mounted && generation == _typingGeneration) {
                    setState(() => _typists = const []);
                  }
                });
              }
            },
            onError: (Object e) {
              if (mounted && generation == _typingGeneration) {
                setState(() => _typists = const []);
              }
            },
            onDone: () {
              if (mounted && generation == _typingGeneration) {
                setState(() => _typists = const []);
              }
            },
          );
    }
  }

  void _typingPreferenceChanged() {
    if (_showTyping != widget.controller.typingPreferences.value.show) {
      setState(_watchTypists);
    }
  }

  bool get _isComposing =>
      _text.value.composing.isValid && !_text.value.composing.isCollapsed;

  static bool _isEnter(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter;

  List<SlashCommand> get _commands => slashCommands(
    conversationTools:
        widget.controller.accountBackend is ConversationToolsBackend,
    polls: widget.controller.canUsePolls,
  );

  /// Commands completing what is typed, unless the reader dismissed them.
  List<SlashCommand> get _commandSuggestions =>
      _hasFiles ||
          _composition != null ||
          _isComposing ||
          _text.text == _commandsDismissedFor
      ? const []
      : completeSlashCommand(_text.text, _commands);

  static final _timeDraft = RegExp(r'^/time\s');
  static final _timeText = RegExp(r'^/time(?:\s|$)');

  /// What a `/time` draft sends, or why it cannot, shown before sending.
  Widget? _timePreview(BloatThemeData theme) {
    final draft = _text.text;
    if (_hasFiles ||
        !_timeDraft.hasMatch(draft) ||
        widget.controller.accountBackend is! ConversationToolsBackend) {
      return null;
    }
    return _TimePreview(
      key: const ValueKey('time-preview'),
      argument: draft.substring('/time'.length),
      // Mirrors the controller: an edit refuses /time unless the message
      // already starts with it, and then keeps it as text.
      edit: switch (_composition) {
        MessageComposition(kind: CompositionKind.edit, :final target) =>
          _timeText.hasMatch(target.body)
              ? _TimeInEdit.kept
              : _TimeInEdit.refused,
        _ => null,
      },
      theme: theme,
    );
  }

  /// Why a slash command typed while replying will not be sent, shown before
  /// sending.
  Widget? _replyCommandHint(BloatThemeData theme) {
    if (_composition?.kind != CompositionKind.reply ||
        widget.controller.accountBackend is! ConversationToolsBackend) {
      return null;
    }
    // Only once the command's name is finished, so typing /me never flashes
    // a hint for /m.
    final text = _text.text;
    if (!RegExp(r'^/\w+\s').hasMatch(text)) return null;
    final error = slashCommandInReplyError(text);
    if (error == null) return null;
    return Container(
      key: const ValueKey('reply-command-hint'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: theme.colors.mutedSurface,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Text(
        error,
        style: theme.text.small.copyWith(color: theme.colors.error),
      ),
    );
  }

  void _completeCommand(SlashCommand command) {
    final takesArgument = command.argument != null;
    final completion = takesArgument ? '${command.command} ' : command.command;
    _commandIndex = 0;
    _text.value = TextEditingValue(
      text: completion,
      selection: TextSelection.collapsed(offset: completion.length),
    );
    if (takesArgument) {
      _focus.requestFocus();
    } else {
      unawaited(_send());
    }
  }

  KeyEventResult _commandKey(KeyEvent event, bool blocked) {
    final commands = _commandSuggestions;
    if (commands.isEmpty ||
        event is! KeyDownEvent ||
        HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isAltPressed ||
        HardwareKeyboard.instance.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.arrowUp) {
      setState(
        () => _commandIndex =
            (_commandIndex.clamp(0, commands.length - 1) +
                (key == LogicalKeyboardKey.arrowDown ? 1 : -1)) %
            commands.length,
      );
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.tab || _isEnter(key)) {
      if (!blocked && !_sending) {
        _completeCommand(commands[_commandIndex.clamp(0, commands.length - 1)]);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      setState(() => _commandsDismissedFor = _text.text);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _completeMention(RoomPerson person) {
    final query = _query;
    if (query == null) return;
    _dismissMentions();
    _text.value = insertMention(_text.value, query, person.id);
    _focus.requestFocus();
  }

  void _dismissMentions() {
    _mentionTimer?.cancel();
    _mentionGeneration++;
    _query = null;
    _suggestions = const [];
    _mentionError = null;
    if (mounted) setState(() {});
  }

  /// The member a command such as /slap names, typed without an @.
  MentionQuery? _commandPerson() {
    if (_composition != null) return null;
    final person = slashCommandPerson(
      _text.text,
      _text.selection.extentOffset,
      _commands,
    );
    return person == null
        ? null
        : (start: person.start, end: _text.text.length, query: person.query);
  }

  void _updateMentions() {
    final backend = widget.controller.accountBackend;
    final mention = mentionQuery(_text.value);
    final next = mention ?? _commandPerson();
    _personForCommand = mention == null && next != null;
    if (next == _query) return;
    _mentionTimer?.cancel();
    final generation = ++_mentionGeneration;
    _query = next;
    _suggestions = const [];
    _mentionError = null;
    _mentionIndex = 0;
    if (next == null || backend is! RoomDirectoryBackend) return;
    _mentionTimer = Timer(const Duration(milliseconds: 150), () async {
      try {
        final directory = await (backend as RoomDirectoryBackend).roomDirectory(
          widget.room.id,
          query: next.query,
        );
        if (!mounted || generation != _mentionGeneration) return;
        final tools = widget.controller.accountBackend;
        var roomCandidate = false;
        // A command names one person, never everyone in the room.
        if (!_personForCommand &&
            next.query.isNotEmpty &&
            'room'.startsWith(next.query.toLowerCase()) &&
            tools is ConversationToolsBackend) {
          try {
            roomCandidate =
                (await (tools as ConversationToolsBackend).roomPolicy(
                  widget.room.id,
                )).notifyRoom;
          } on ChatFailure {
            // Member completions still come from the room directory when the
            // homeserver cannot confirm permission to notify everyone.
          }
        }
        if (!mounted || generation != _mentionGeneration) return;
        setState(
          () => _suggestions = [
            if (roomCandidate)
              const RoomPerson(
                id: '@room',
                name: 'Everyone in this room',
                membership: 'join',
              ),
            ...directory.members
                .where(
                  (m) =>
                      m.membership == 'join' &&
                      m.id != widget.controller.backend.userId,
                )
                .take(roomCandidate ? 4 : 5),
          ],
        );
      } catch (_) {
        if (mounted && generation == _mentionGeneration) {
          setState(
            () => _mentionError = 'Member suggestions unavailable. You can still type a full Matrix ID.',
          );
        }
      }
    });
  }

  KeyEventResult _mentionKey(KeyEvent event) {
    if (event is! KeyDownEvent ||
        _isComposing ||
        HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isAltPressed ||
        HardwareKeyboard.instance.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    if (_suggestions.isNotEmpty) {
      if (event.logicalKey == LogicalKeyboardKey.arrowDown ||
          event.logicalKey == LogicalKeyboardKey.arrowUp) {
        setState(
          () => _mentionIndex =
              (_mentionIndex +
                  (event.logicalKey == LogicalKeyboardKey.arrowDown ? 1 : -1)) %
              _suggestions.length,
        );
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.tab ||
          _isEnter(event.logicalKey)) {
        _completeMention(_suggestions[_mentionIndex]);
        return KeyEventResult.handled;
      }
    }
    if (_query != null && event.logicalKey == LogicalKeyboardKey.escape) {
      _dismissMentions();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  bool get _sending =>
      widget.controller.pendingSubmissions.value.containsKey(_draftKey);
  bool _syncing = false;
  MessageComposition? _composition;
  final _attachments = <DesktopFile>[];
  StreamSubscription<DesktopEvent>? _desktopEvents;
  bool _queuingAttachments = false;
  bool _askingToCompress = false;
  int _editRequest = 0;

  Future<void> _editLast() async {
    final request = ++_editRequest;
    final controller = widget.controller;
    final revision = controller.composerEditRevision;
    bool current() =>
        mounted &&
        request == _editRequest &&
        widget.active &&
        _focus.hasFocus &&
        controller.composerEditRevision == revision &&
        _attachments.isEmpty &&
        !_sending &&
        !_isComposing;
    void report(String message) {
      if (current()) _attachmentError(message);
    }

    try {
      await controller.editLastSentMessage(
        _draftKey,
        isCurrent: current,
        onUnavailable: report,
      );
    } catch (error) {
      report(
        error is ChatFailure
            ? error.message
            : 'Could not find your last message.',
      );
    }
  }

  DesktopFile? _transferringAttachment;

  ExpressionTab _expressionTab = ExpressionTab.emoji;

  Completer<void>? _pickerLifetime;

  void _dismissExpressions() {
    final picker = _pickerLifetime;
    if (picker != null && !picker.isCompleted) picker.complete();
  }

  Future<void> _openExpressions() async {
    if (_pickerLifetime != null) return;
    final owner = widget.controller;
    final draftKey = _draftKey;
    final room = widget.room.id;
    final thread = widget.threadRootId;
    final lifetime = _pickerLifetime = Completer<void>();
    bool current() =>
        mounted &&
        !lifetime.isCompleted &&
        widget.active &&
        widget.controller == owner &&
        _draftKey == draftKey &&
        owner.isCurrentComposer(room, thread);
    // Stickers are separate events: they cannot be edits, and replying with
    // one is not supported yet. Emoji are text and work in every mode.
    final String? stickersUnavailable = !owner.canUseStickers
        ? null
        : !owner.acceptingSends
        ? 'Stickers are unavailable in this conversation.'
        : _composition?.kind == CompositionKind.edit
        ? 'Stickers cannot replace the text of a message you are editing.'
        : _composition != null
        ? 'Stickers cannot be sent as replies yet. Cancel the reply to send one.'
        : null;
    try {
      await showExpressionPicker(
        context,
        owner,
        room,
        threadRootId: thread,
        initialTab: _expressionTab,
        stickersUnavailable: stickersUnavailable,
        isCurrent: current,
        dismissed: lifetime.future,
        onTabChanged: (tab) => _expressionTab = tab,
        onEmoji: _insertText,
      );
    } finally {
      _dismissExpressions();
      _pickerLifetime = null;
    }
    if (mounted &&
        widget.active &&
        widget.controller == owner &&
        ModalRoute.of(context)?.isCurrent == true) {
      _focus.requestFocus();
    }
  }

  /// Replace the selection, or append when the field never had one.
  bool _insertText(String text) {
    final value = _text.value;
    final range = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: value.text.length);
    final next = value
        .replaced(range, text)
        .copyWith(
          selection: TextSelection.collapsed(offset: range.start + text.length),
          composing: TextRange.empty,
        );
    _text.value = next;
    return _text.text == next.text;
  }

  Future<void> _pick({bool paste = false}) async {
    final owner = widget.controller;
    final destination = _draftKey;
    bool current() =>
        mounted &&
        widget.active &&
        widget.controller == owner &&
        _draftKey == destination;
    owner.recordComposerInteraction();
    try {
      var photos = false;
      if (!paste && mobilePlatform) {
        final choice = await showBloatActionSheet<bool>(
          context: context,
          builder: (context) => MobileChoiceSheet(
            title: 'Add attachment',
            actions: [
              MobileSheetAction(
                defaultTargetPlatform == TargetPlatform.android
                    ? 'Photos and Videos'
                    : 'Photo Library',
                icon: CupertinoIcons.photo_on_rectangle,
                onPressed: () => Navigator.pop(context, true),
              ),
              MobileSheetAction(
                'Browse Files',
                icon: CupertinoIcons.folder,
                onPressed: () => Navigator.pop(context, false),
              ),
            ],
          ),
        );
        if (choice == null || !current()) return;
        photos = choice;
      }
      final files = photos
          ? await widget.desktop.pickPhotos()
          : await widget.desktop.pickAttachments(paste: paste);
      if (!current()) {
        for (final file in files) {
          await file.close();
        }
        return;
      }
      _stage(files);
    } catch (error) {
      if (!current()) return;
      _attachmentError(
        error is PlatformException && error.code == 'unsupported'
            ? 'File attachments are unavailable on this platform.'
            : fileFailureMessage(
                error,
                'Could not open the attachment. Select the file again.',
              ),
      );
    }
  }

  void _attachmentError(String text) {
    if (mounted) {
      showBloatNotice(context, text);
    }
  }

  void _stage(List<DesktopFile> values) {
    if (mounted && widget.active && _composition != null && values.isNotEmpty) {
      for (final file in values) {
        unawaited(file.close().catchError((Object _) {}));
      }
      _attachmentError(
        'Finish or cancel the reply or edit before attaching files.',
      );
      return;
    }
    if (!mounted ||
        !widget.active ||
        _composition != null ||
        _queuingAttachments ||
        _askingToCompress ||
        widget.controller.roomActions.value[widget.room.id]?.blocksSending ==
            true ||
        values.isEmpty) {
      for (final file in values) {
        unawaited(file.close().catchError((Object _) {}));
      }
      return;
    }
    if (_attachments.length + values.length > 4) {
      for (final file in values) {
        unawaited(file.close().catchError((Object _) {}));
      }
      _attachmentError('Choose up to four attachments at a time.');
      return;
    }
    widget.controller.recordComposerInteraction();
    setState(() => _attachments.addAll(values));
    _focus.requestFocus();
  }

  bool get _canAttach =>
      widget.desktop.pickerAvailable &&
      widget.controller.backend is MediaBackend &&
      (widget.threadRootId == null ||
          widget.controller.backend is ThreadMediaBackend);

  Future<bool> _queueAttachments(String body, {required bool compress}) async {
    final controller = widget.controller,
        destination = _draftKey,
        room = widget.room.id,
        root = widget.threadRootId;
    final files = List.of(_attachments);
    // A thread or the room details covering this chat do not stop it.
    bool canContinue() =>
        widget.controller == controller &&
        _draftKey == destination &&
        controller.acceptingSends &&
        controller.pendingAttachmentBackend(room) != null;
    setState(() => _queuingAttachments = true);
    try {
      for (final attachment in files) {
        if (!mounted || !canContinue()) return false;
        _transferringAttachment = attachment;
        CompressedImage? compressed;
        if (compress && canCompressImage(attachment.mime, attachment.size)) {
          compressed = await _compressed(attachment);
          // This file was already submitted to the captured room. It can
          // finish after navigation, but only this composer can start another
          // file, or ask for a different send while it is showing.
          if (compressed == null) {
            if (!mounted || !widget.active || !canContinue()) return false;
            final confirmed = await showBloatDialog<bool>(
              context: context,
              builder: (_) => SendOriginalDialog(name: attachment.name),
            );
            if (confirmed != true || !mounted || !canContinue()) return false;
          }
        }
        final backend = controller.pendingAttachmentBackend(room);
        if (backend == null) return false;
        final caption =
            identical(attachment, files.last) && body.trim().isNotEmpty
            ? body
            : null;
        final name = compressed?.name ?? attachment.name;
        final mime = compressed?.mime ?? attachment.mime;
        if (backend is MediaTransferBackend) {
          await (backend as MediaTransferBackend).sendAttachmentStream(
            room,
            name,
            mime,
            compressed?.bytes.length ?? attachment.size,
            compressed == null
                ? attachment.openRead()
                : Stream.value(compressed.bytes),
            threadRoot: root,
            caption: caption,
          );
        } else if (root != null) {
          await (backend as ThreadMediaBackend).sendThreadAttachment(
            room,
            root,
            name,
            mime,
            compressed?.bytes ?? attachment.bytes,
            caption: caption,
          );
        } else {
          await (backend as MediaBackend).sendAttachment(
            room,
            name,
            mime,
            compressed?.bytes ?? attachment.bytes,
            caption: caption,
          );
        }
        if (mounted) setState(() => _attachments.remove(attachment));
        await attachment.close().catchError((Object _) {});
        _transferringAttachment = null;
      }
      return true;
    } finally {
      if (!mounted) {
        await _transferringAttachment?.close().catchError((Object _) {});
      }
      _transferringAttachment = null;
      if (mounted) setState(() => _queuingAttachments = false);
    }
  }

  Future<CompressedImage?> _compressed(DesktopFile attachment) async {
    try {
      final Uint8List bytes;
      if (attachment.isStreamed) {
        final builder = BytesBuilder(copy: false);
        await for (final chunk in attachment.openRead()) {
          builder.add(chunk);
        }
        bytes = builder.takeBytes();
      } else {
        bytes = attachment.bytes;
      }
      return await compressImage(bytes, attachment.name);
    } catch (_) {
      return null;
    }
  }

  /// Whether to compress the images among the attachments: the saved choice,
  /// or the user's answer while Bloat still asks. Null cancels the send.
  Future<bool?> _compressionChoice() async {
    final images = _attachments
        .where((file) => canCompressImage(file.mime, file.size))
        .length;
    final preferences = BloatTheme.of(context).preferences;
    if (images == 0 || !preferences.askToCompressImages) {
      return preferences.compressImages;
    }
    final owner = widget.controller, destination = _draftKey;
    setState(() => _askingToCompress = true);
    final CompressImagesChoice? choice;
    try {
      choice = await showBloatDialog<CompressImagesChoice>(
        context: context,
        builder: (_) => CompressImagesDialog(count: images),
      );
    } finally {
      if (mounted) setState(() => _askingToCompress = false);
    }
    if (choice == null ||
        !mounted ||
        !widget.active ||
        widget.controller != owner ||
        _draftKey != destination) {
      return null;
    }
    if (choice.remember) {
      AppearanceUpdates.maybeOf(context)?.call(
        BloatTheme.of(context).preferences.copyWith(
          compressImages: choice.compress,
          askToCompressImages: false,
        ),
      );
    }
    return choice.compress;
  }

  @override
  void initState() {
    super.initState();
    final draft = widget.controller.composerTextFor(_draftKey);
    _text = TextEditingController.fromValue(
      TextEditingValue(
        text: draft,
        selection: TextSelection.collapsed(offset: draft.length),
      ),
    )..addListener(_changed);
    _composition = widget.controller.compositionFor(_draftKey);
    _previousText = _text.text;
    widget.controller.typingPreferences.addListener(_typingPreferenceChanged);
    _watchTypists();
    _focus.addListener(_attachmentFocusChanged);
    widget.focusRequests?.addListener(_focus.requestFocus);
    if (_canAttach && widget.desktop.filesAvailable) {
      _desktopEvents = widget.desktop.events.listen(
        (event) {
          final context = switch (event) {
            DesktopFilesDropped(:final context) ||
            DesktopDropFailed(:final context) => context,
            _ => null,
          };
          if (context == null ||
              (widget.controller.attachmentComposer.value ?? widget.room.id) !=
                  _draftKey ||
              !widget.controller.attachmentDrops.accepts(
                target: _draftKey,
                context: context.context,
                epoch: context.epoch,
              )) {
            return;
          }
          if (event is DesktopFilesDropped) {
            // No other composer takes a drop for this destination. Staging
            // closes the files when this composer is covered and inactive.
            _stage(event.files);
          } else if (event is DesktopDropFailed && widget.active) {
            _attachmentError(
              'Could not open dropped files. Choose up to four nonempty files.',
            );
          }
        },
        onError: (Object _) {
          // A stream error has no reliable event type or drop destination.
          // Discard it and keep listening; routed file failures still report
          // their notice above.
        },
      );
    }
    widget.controller.compositions.addListener(_composerChanged);
    widget.controller.pendingSubmissions.addListener(_composerChanged);
    _syncFocus(
      request:
          widget.threadRootId != null && widget.controller.focusThreadOnOpen,
    );
  }

  void _attachmentFocusChanged() {
    if (!_focus.hasFocus) {
      _editRequest++;
      widget.controller.stopTyping(this);
    }
    if (_focus.hasFocus && widget.active) {
      widget.controller.focusAttachmentComposer(_draftKey);
    }
  }

  void _syncFocus({bool request = true}) {
    if (!widget.active &&
        widget.controller.attachmentComposer.value == _draftKey) {
      widget.controller.focusAttachmentComposer(widget.room.id);
    }
    _focus.canRequestFocus = widget.active;
    if (widget.active && request && !mobilePlatform) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active) _focus.requestFocus();
      });
    } else if (_focus.hasFocus) {
      _focus.unfocus();
    }
  }

  @override
  void didUpdateWidget(MessageComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.active ||
        oldWidget.controller != widget.controller ||
        oldWidget.room.id != widget.room.id ||
        oldWidget.draftKey != widget.draftKey ||
        oldWidget.threadRootId != widget.threadRootId) {
      _dismissExpressions();
    }
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.typingPreferences.removeListener(
        _typingPreferenceChanged,
      );
      widget.controller.typingPreferences.addListener(_typingPreferenceChanged);
    }
    if (oldWidget.active != widget.active ||
        oldWidget.controller != widget.controller ||
        oldWidget.room.id != widget.room.id) {
      oldWidget.controller.stopTyping(this);
      _watchTypists();
    }
    if (oldWidget.focusRequests != widget.focusRequests) {
      oldWidget.focusRequests?.removeListener(_focus.requestFocus);
      widget.focusRequests?.addListener(_focus.requestFocus);
    }
    if (oldWidget.active != widget.active) _syncFocus();
  }

  void _changed() {
    final changed = _previousText != _text.text;
    _previousText = _text.text;
    if (changed) _commandIndex = 0;
    if (_syncing) return;
    if (changed && _focus.hasFocus && widget.active) {
      if (_text.text.isEmpty) {
        widget.controller.stopTyping(this);
      } else {
        widget.controller.recordTyping(this, widget.room.id);
      }
    }
    if (!widget.controller.saveComposerText(_draftKey, _text.text)) {
      _syncFromController();
      _attachmentError(
        'This input exceeds the saved-draft limit. The previous text is kept; finish another draft or paste a smaller selection.',
      );
    }
    _updateMentions();
    setState(() {});
  }

  void _syncFromController() {
    final value = widget.controller.composerTextFor(_draftKey);
    if (_text.text != value) {
      _mentionTimer?.cancel();
      _mentionGeneration++;
      _query = null;
      _suggestions = const [];
      _mentionError = null;
      _syncing = true;
      _text.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
      _syncing = false;
    }
  }

  void _composerChanged() {
    if (!mounted) return;
    final next = widget.controller.compositionFor(_draftKey);
    final focus =
        next?.kind != _composition?.kind ||
        next?.target.id != _composition?.target.id;
    if (focus) _dismissExpressions();
    _composition = next;
    _syncFromController();
    setState(() {});
    // An edit or reply can be cleared by a delayed queue acknowledgement.
    // Only starting a composition should move focus here.
    if (focus && next != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active && _composition != null) {
          _focus.requestFocus();
        }
      });
    }
  }

  bool get _invalidTarget => switch (_composition?.kind) {
    CompositionKind.reply =>
      !_composition!.targetLoaded || !_composition!.target.canReply,
    CompositionKind.edit =>
      !_composition!.targetLoaded || !_composition!.target.canEdit,
    null => false,
  };

  Future<void> _loadOriginal() async {
    final event = _composition?.target.eventId;
    if (event == null) return;
    try {
      await widget.controller.navigateToEvent(widget.room, event);
    } catch (error) {
      _attachmentError(
        error is ChatFailure
            ? error.message
            : 'Could not load the original message. Your text has been kept.',
      );
    }
  }

  bool get _hasFiles => _attachments.isNotEmpty && _composition == null;
  bool get _hasContent =>
      _hasFiles ||
      _text.text.trim().isNotEmpty ||
      (_composition?.kind == CompositionKind.edit &&
          _composition?.target.attachment != null);

  bool get _canSend =>
      widget.active &&
      !_sending &&
      !_queuingAttachments &&
      !_askingToCompress &&
      !_invalidTarget &&
      widget.controller.roomActions.value[widget.room.id]?.blocksSending !=
          true &&
      _hasContent;

  Future<void> _send() async {
    if (!_canSend) return;
    var compress = false;
    if (_hasFiles) {
      final choice = await _compressionChoice();
      if (choice == null || !mounted || !_canSend) return;
      compress = choice;
    }
    final body = _text.text;
    // Return from the send button now. A queue acknowledgement may arrive
    // after the user has already started typing in another field or pane.
    _focus.requestFocus();
    widget.controller.stopTyping(this);
    widget.controller.recordComposerInteraction();
    try {
      if (_hasFiles) {
        await widget.controller.submitAttachments(
          widget.room.id,
          _draftKey,
          body,
          () => _queueAttachments(body, compress: compress),
          threadRoot: widget.threadRootId,
        );
      } else if (_composition == null &&
          RegExp(r'^/poll(?:\s|$)').hasMatch(body)) {
        if (body.trimRight() != '/poll') {
          throw const ChatFailure(
            'Use /poll on its own to open the poll editor.',
          );
        }
        if (!widget.controller.canUsePolls ||
            !widget.controller.acceptingSends) {
          throw const ChatFailure(
            'Poll creation is unavailable in this conversation.',
          );
        }
        // Consume the command before opening the form. A later dismissal or
        // account switch must never clear a replacement draft.
        if (!widget.controller.saveComposerText(_draftKey, '')) return;
        setState(_syncFromController);
        await showPollDialog(
          context,
          widget.controller,
          widget.room.id,
          threadRootId: widget.threadRootId,
        );
      } else {
        await widget.controller.submitMessage(
          widget.room.id,
          body,
          draftKey: _draftKey,
          threadRootId: widget.threadRootId,
        );
      }
      if (!mounted) return;
      _syncFromController();
    } catch (error) {
      if (mounted) {
        showBloatNotice(
          context,
          error is ChatFailure
              ? error.message
              : 'Could not queue your message. Your draft has been kept.',
        );
      }
    }
  }

  @override
  void dispose() {
    _dismissExpressions();
    for (final file in _attachments.where(
      (file) => !identical(file, _transferringAttachment),
    )) {
      unawaited(file.close().catchError((Object _) {}));
    }
    unawaited(_desktopEvents?.cancel());
    _mentionTimer?.cancel();
    _mentionGeneration++;
    _typingGeneration++;
    _typingExpiry?.cancel();
    unawaited(_typing?.cancel());
    widget.controller.typingPreferences.removeListener(
      _typingPreferenceChanged,
    );
    widget.controller.stopTyping(this);
    _text.removeListener(_changed);
    widget.controller.compositions.removeListener(_composerChanged);
    widget.controller.pendingSubmissions.removeListener(_composerChanged);
    _text.dispose();
    widget.focusRequests?.removeListener(_focus.requestFocus);
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: widget.controller.roomActions,
    builder: (context, actions, _) =>
        _buildComposer(context, actions[widget.room.id]?.blocksSending == true),
  );

  Widget _fileChips(double maxWidth) => ConstrainedBox(
    key: const ValueKey('staged-files'),
    constraints: BoxConstraints(maxWidth: maxWidth),
    child: Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Wrap(
        spacing: 4,
        runSpacing: 3,
        children: [
          for (final file in _attachments)
            BloatAttachmentTag(
              label: GlassTooltip(
                message: file.name,
                excludeFromSemantics: true,
                child: Text(
                  file.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              onDeleted: _queuingAttachments
                  ? null
                  : () {
                      widget.controller.recordComposerInteraction();
                      setState(() => _attachments.remove(file));
                      unawaited(file.close().catchError((Object _) {}));
                      _focus.requestFocus();
                    },
            ),
        ],
      ),
    ),
  );

  Widget _buildComposer(BuildContext context, bool blocked) {
    final draftKey = _draftKey;
    final theme = BloatTheme.of(context);
    final touch = mobilePlatform;
    final inputStyle = TextStyle(
      fontSize: touch ? 16 : 13,
      height: touch ? 1.25 : 1.5,
    );
    final colors = theme.colors;
    final target = _composition?.target;
    final replyImage =
        target != null &&
            _composition?.kind == CompositionKind.reply &&
            !_invalidTarget
        ? quotedImageFor(
            widget.controller.backendForMessage(target),
            widget.room.id,
            target.eventId,
            target.attachment,
            autoPreview: theme.preferences.showInlineImages,
          )
        : null;
    // Formatting leads the bar so its "Aa" never reads as part of the text.
    Widget composerBar(Widget format, List<Widget> controls) {
      final attach = _canAttach
          ? BloatIconButton(
              tooltip: 'Attach files',
              onPressed: blocked || _queuingAttachments || _composition != null
                  ? null
                  : () => _pick(),
              icon: touch
                  ? const Icon(CupertinoIcons.plus, size: 21)
                  : const BloatSymbolIcon(BloatSymbol.attach, size: 17),
            )
          : null;
      final expressions = BloatIconButton(
        key: const ValueKey('composer-stickers'),
        tooltip: widget.controller.canUseStickers
            ? 'Emoji and stickers'
            : 'Emoji',
        onPressed: blocked ? null : () => unawaited(_openExpressions()),
        icon: Icon(CupertinoIcons.smiley, size: touch ? 21 : 17),
      );
      final field = GlassSurface(
        key: const ValueKey('composer-glass'),
        material: touch ? GlassMaterial.clear : GlassMaterial.regular,
        padding: touch
            ? const EdgeInsets.symmetric(horizontal: 4)
            : const EdgeInsets.fromLTRB(11, 3, 5, 3),
        borderRadius: BorderRadius.circular(touch ? 26 : 8),
        shadow: false,
        focused: _focus.hasFocus,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: touch ? 44 : 0),
          // Controls stay beside the last line as the message grows. On
          // touch each is centered in a band as tall as a single-line field.
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (touch)
                SizedBox(height: 44, child: Center(child: format))
              else
                format,
              if (!touch && attach != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: attach,
                ),
              if (touch)
                SizedBox(height: 44, child: Center(child: expressions))
              else
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: expressions,
                ),
              ...controls,
            ],
          ),
        ),
      );
      if (!touch || attach == null) return field;
      return Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          GlassSurface(
            key: const ValueKey('mobile-attach'),
            material: GlassMaterial.clear,
            shadow: false,
            child: SizedBox.square(dimension: 44, child: attach),
          ),
          const SizedBox(width: 8),
          Expanded(child: field),
        ],
      );
    }

    return Padding(
      padding: touch
          ? const EdgeInsets.symmetric(horizontal: 20)
          : const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_typists.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '${_typists.take(3).join(", ")} ${_typists.length == 1 ? "is" : "are"} typing…',
                style: theme.text.small,
              ),
            ),
          ?_timePreview(theme),
          ?_replyCommandHint(theme),
          if (_commandSuggestions case final commands when commands.isNotEmpty)
            TextFieldTapRegion(
              child: Container(
                key: const ValueKey('command-suggestions'),
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: colors.mutedSurface,
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (index, command) in commands.indexed)
                      Semantics(
                        selected:
                            index ==
                            _commandIndex.clamp(0, commands.length - 1),
                        button: true,
                        label: '${command.command}, ${command.description}',
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          key: ValueKey('command-${command.name}'),
                          onTap: blocked || _sending
                              ? null
                              : () => _completeCommand(command),
                          child: Container(
                            color:
                                index ==
                                    _commandIndex.clamp(0, commands.length - 1)
                                ? colors.accent.withValues(alpha: .14)
                                : null,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 5,
                            ),
                            child: ExcludeSemantics(
                              child: Row(
                                children: [
                                  Text(
                                    command.command,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (command.argument
                                      case final argument?) ...[
                                    const SizedBox(width: 5),
                                    Text(argument, style: theme.text.small),
                                  ],
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Text(
                                      command.description,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: TextAlign.end,
                                      style: theme.text.small.copyWith(
                                        color: colors.secondaryText,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          if (_suggestions.isNotEmpty || _mentionError != null)
            TextFieldTapRegion(
              child: Container(
                key: const ValueKey('mention-suggestions'),
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: colors.mutedSurface,
                  borderRadius: BorderRadius.circular(7),
                ),
                child: _mentionError != null
                    ? Padding(
                        padding: const EdgeInsets.all(8),
                        child: Text(
                          _mentionError!,
                          style: BloatTheme.of(context).text.small,
                        ),
                      )
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final (index, person) in _suggestions.indexed)
                            Semantics(
                              selected: index == _mentionIndex,
                              button: true,
                              label: 'Mention ${person.name}, ${person.id}',
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                key: ValueKey('mention-${person.id}'),
                                onTap: () => _completeMention(person),
                                child: Container(
                                  color: index == _mentionIndex
                                      ? colors.accent.withValues(alpha: .14)
                                      : null,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 5,
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          person.name,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Flexible(
                                        child: Text(
                                          person.id,
                                          overflow: TextOverflow.ellipsis,
                                          style: BloatTheme.of(context)
                                              .text
                                              .small,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
              ),
            ),
          if (_composition != null)
            Container(
              key: const ValueKey('composer-context'),
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.only(left: 12, top: 6, bottom: 6),
              decoration: BoxDecoration(
                color: colors.mutedSurface,
                border: Border(
                  left: BorderSide(color: colors.accent, width: 2),
                ),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(
                children: [
                  if (replyImage != null)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 96),
                      child: replyImage,
                    )
                  else
                    Icon(
                      _composition!.kind == CompositionKind.edit
                          ? CupertinoIcons.pencil
                          : CupertinoIcons.arrowshape_turn_up_left,
                      size: 17,
                    ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _composition!.kind == CompositionKind.edit
                              ? 'Editing your message'
                              : 'Replying to ${_composition!.target.senderName}',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          !_composition!.targetLoaded
                              ? 'The original message needs to be loaded before sending.'
                              : _invalidTarget
                              ? 'This message can no longer be changed. Your text is kept below.'
                              : _composition!.target.previewBody,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.secondaryText,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!_composition!.targetLoaded &&
                      _composition!.target.eventId != null)
                    BloatTextButton(
                      onPressed: _loadOriginal,
                      child: const Text('Load original'),
                    ),
                  BloatIconButton(
                    tooltip: _composition!.kind == CompositionKind.edit
                        ? 'Cancel editing (Escape)'
                        : 'Cancel reply (Escape)',
                    onPressed: () {
                      widget.controller.cancelComposition(_draftKey);
                      _focus.requestFocus();
                    },
                    icon: const Icon(CupertinoIcons.xmark, size: 17),
                  ),
                ],
              ),
            ),
          composerBar(
            Padding(
              padding: touch
                  ? EdgeInsets.zero
                  : const EdgeInsets.only(bottom: 2),
              child: BloatMenuButton<MessageFormat>(
                key: const ValueKey('composer-format'),
                tooltip: 'Format message (Markdown)',
                icon: const Icon(CupertinoIcons.textformat, size: 17),
                itemBuilder: (_) => [
                  for (final (format, label) in const [
                    (MessageFormat.bold, 'Bold'),
                    (MessageFormat.italic, 'Italic'),
                    (MessageFormat.code, 'Inline code'),
                    (MessageFormat.codeBlock, 'Code block'),
                    (MessageFormat.quote, 'Quote'),
                  ])
                    BloatMenuItem(
                      value: format,
                      enabled: !blocked && !_isComposing,
                      child: Text(label),
                    ),
                ],
                onSelected: (format) {
                  if (blocked || _isComposing) return;
                  _text.value = formatMessageSelection(_text.value, format);
                  _focus.requestFocus();
                },
              ),
            ),
            [
              Expanded(
                child: Focus(
                  onFocusChange: (focused) {
                    if (!focused) _dismissMentions();
                  },
                  onKeyEvent: (_, event) {
                    if (_commandKey(event, blocked) == KeyEventResult.handled ||
                        _mentionKey(event) == KeyEventResult.handled) {
                      return KeyEventResult.handled;
                    }
                    final keyboard = HardwareKeyboard.instance;
                    if (event is KeyDownEvent &&
                        event.logicalKey == LogicalKeyboardKey.arrowUp &&
                        !keyboard.isShiftPressed &&
                        !keyboard.isControlPressed &&
                        !keyboard.isAltPressed &&
                        !keyboard.isMetaPressed &&
                        !blocked &&
                        widget.active &&
                        !_isComposing &&
                        !_sending &&
                        _text.text.isEmpty &&
                        _attachments.isEmpty &&
                        _composition == null &&
                        widget.controller.canActOnMessages) {
                      unawaited(_editLast());
                      return KeyEventResult.handled;
                    }
                    if (event is KeyDownEvent &&
                        desktopShortcut(
                          LogicalKeyboardKey.keyV,
                          shift: true,
                        ).accepts(event, HardwareKeyboard.instance) &&
                        !_isComposing &&
                        _canAttach &&
                        widget.desktop.filesAvailable) {
                      unawaited(_pick(paste: true));
                      return KeyEventResult.handled;
                    }
                    if (event is KeyDownEvent &&
                        event.logicalKey == LogicalKeyboardKey.escape &&
                        !_isComposing &&
                        _composition != null) {
                      widget.controller.cancelComposition(_draftKey);
                      return KeyEventResult.handled;
                    }
                    if (event is KeyDownEvent &&
                        _isEnter(event.logicalKey) &&
                        !HardwareKeyboard.instance.isShiftPressed &&
                        !HardwareKeyboard.instance.isAltPressed &&
                        (usesCommandKey ||
                            !HardwareKeyboard.instance.isMetaPressed) &&
                        (theme.preferences.sendKey == SendKey.enter ||
                            HardwareKeyboard.instance.isMetaPressed ||
                            HardwareKeyboard.instance.isControlPressed) &&
                        !_isComposing) {
                      unawaited(_send());
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: Actions(
                    actions: <Type, Action<Intent>>{
                      if (_canAttach && widget.desktop.filesAvailable)
                        PasteTextIntent: _AttachmentPasteAction(
                          desktop: widget.desktop,
                          onInvoked:
                              widget.controller.recordComposerInteraction,
                          stage: _stage,
                          textOnly: () =>
                              _composition != null || _queuingAttachments,
                          insertText: _insertText,
                          alive: () =>
                              mounted && widget.active && draftKey == _draftKey,
                          onError: _attachmentError,
                        ),
                    },
                    child: LayoutBuilder(
                      builder: (context, constraints) => BloatTextField(
                        key: const ValueKey('message-input'),
                        leading: _hasFiles
                            ? _fileChips(constraints.maxWidth / 2)
                            : null,
                        controller: _text,
                        enabled: !blocked,
                        focusNode: _focus,
                        minLines: 1,
                        maxLines: 7,
                        keyboardType: TextInputType.multiline,
                        textCapitalization: TextCapitalization.sentences,
                        spellCheck: true,
                        placeholder: _hasFiles
                            ? (_attachments.length == 1
                                  ? 'Add a caption…'
                                  : 'Caption for ${_attachments.last.name}…')
                            : widget.threadRootId == null
                            ? 'Message ${widget.room.name}'
                            : 'Reply in thread',
                        // A single line fills the touch field's 44 pt height.
                        padding: EdgeInsets.symmetric(vertical: touch ? 12 : 7),
                        chrome: false,
                        style: inputStyle,
                        placeholderStyle: touch
                            ? inputStyle.copyWith(color: colors.secondaryText)
                            : null,
                      ),
                    ),
                  ),
                ),
              ),
              if (touch && (_hasContent || _sending))
                ComposerSendButton(
                  key: const ValueKey('send-message'),
                  label: _composition?.kind == CompositionKind.edit
                      ? 'Save edit'
                      : _hasFiles
                      ? 'Send attachments and caption'
                      : 'Send message',
                  edit: _composition?.kind == CompositionKind.edit,
                  busy: _sending,
                  onPressed:
                      blocked || _sending || _invalidTarget || !_hasContent
                      ? null
                      : _send,
                )
              else if (!touch)
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: BloatIconButton.filled(
                    key: const ValueKey('send-message'),
                    tooltip: _composition?.kind == CompositionKind.edit
                        ? 'Save edit'
                        : _hasFiles
                        ? 'Send attachments and caption'
                        : theme.preferences.sendKey == SendKey.enter
                        ? 'Send message (Enter)'
                        : 'Send message (${desktopShortcutLabel('Enter')})',
                    onPressed:
                        blocked || _sending || _invalidTarget || !_hasContent
                        ? null
                        : _send,
                    icon: _sending
                        ? const SizedBox.square(
                            dimension: 18,
                            child: BloatActivityIndicator(),
                          )
                        : Icon(
                            _composition?.kind == CompositionKind.edit
                                ? CupertinoIcons.checkmark
                                : CupertinoIcons.arrow_up,
                            size: 17,
                          ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _AttachmentPasteAction extends Action<PasteTextIntent> {
  _AttachmentPasteAction({
    required this.desktop,
    required this.onInvoked,
    required this.stage,
    required this.textOnly,
    required this.insertText,
    required this.alive,
    required this.onError,
  });
  final DesktopServices desktop;
  final VoidCallback onInvoked;
  final ValueChanged<List<DesktopFile>> stage;
  final bool Function() textOnly;
  final ValueChanged<String> insertText;
  final bool Function() alive;

  /// Shows a failure notice. Native reasons, such as a file limit, replace
  /// the generic text.
  final ValueChanged<String> onError;
  static const _failure = 'Could not paste the attachment.';
  @override
  Object? invoke(PasteTextIntent intent) {
    onInvoked();
    final fallback = callingAction;
    unawaited(_paste(intent, fallback));
    return null;
  }

  Future<void> _paste(
    PasteTextIntent intent,
    Action<PasteTextIntent>? fallback,
  ) async {
    try {
      List<DesktopFile> files;
      String? clipboardText;
      try {
        files = await desktop.pickAttachments(
          paste: true,
          onPasteText: (value) => clipboardText = value,
        );
      } on PlatformException catch (error) {
        if (error.code != 'unsupported') rethrow;
        files = const [];
      }
      if (files.isNotEmpty) {
        // Normal paste prefers the selected text when an application also
        // provides a picture: a browser or editor copies both. A file copied
        // in a file manager attaches, although the manager also publishes its
        // name as text. Shift-paste explicitly requests the attachment.
        var keepFiles = false;
        try {
          final preferText =
              textOnly() || files.every((file) => file.clipboardImage);
          final text = preferText
              ? clipboardText ?? await _readPasteText()
              : null;
          if (!alive()) return;
          if (text != null && text.isNotEmpty) {
            insertText(text);
          } else if (textOnly()) {
            onError(_failure);
          } else {
            stage(files);
            keepFiles = true;
          }
        } finally {
          if (!keepFiles) await Future.wait(files.map((file) => file.close()));
        }
      } else if (alive()) {
        if (clipboardText case final text?) {
          insertText(text);
        } else {
          fallback?.invoke(intent);
        }
      }
    } catch (error) {
      if (alive()) onError(fileFailureMessage(error, _failure));
    }
  }

  // The native picker can return a usable image even if the text flavor
  // is unavailable through Flutter's separate clipboard channel.
  Future<String?> _readPasteText() async {
    try {
      return (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}

enum _TimeInEdit { refused, kept }

/// The `/time` preview. It is read again at each minute, as sending reads
/// the time then, so that `now` or `in 2 hours` shows what will be sent.
class _TimePreview extends StatefulWidget {
  const _TimePreview({
    super.key,
    required this.argument,
    required this.edit,
    required this.theme,
  });

  final String argument;
  final _TimeInEdit? edit;
  final BloatThemeData theme;

  @override
  State<_TimePreview> createState() => _TimePreviewState();
}

class _TimePreviewState extends State<_TimePreview> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  void _schedule() {
    final now = DateTime.now();
    final next = DateTime(
      now.year,
      now.month,
      now.day,
      now.hour,
      now.minute,
    ).add(const Duration(minutes: 1));
    _tick = Timer(next.difference(now), () {
      if (!mounted) return;
      setState(() {});
      _schedule();
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = widget.theme;
    final String line;
    String? detail;
    var failed = false;
    switch (widget.edit) {
      case _TimeInEdit.refused:
        line = timeCommandInEdit;
        failed = true;
      case _TimeInEdit.kept:
        line = 'An edit keeps its text as written; this is not read as /time.';
      case null:
        final result = resolveTimeCommand(widget.argument, now: DateTime.now());
        if (result.command case final command?) {
          line =
              'Sends ${command.text}'
              '${command.message == null ? '' : ' — ${command.message}'}';
          detail = command.utcText;
        } else {
          line = result.error!;
          failed = widget.argument.trim().isNotEmpty;
        }
    }
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: theme.colors.mutedSurface,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            line,
            style: failed
                ? theme.text.small.copyWith(color: theme.colors.error)
                : theme.text.body,
          ),
          if (detail != null) Text(detail, style: theme.text.small),
        ],
      ),
    );
  }
}
