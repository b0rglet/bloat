import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoIcons, IconData;

/// One icon per message action, shared by the iOS action list, the desktop
/// hover buttons and the settings that choose them.
IconData messageActionIcon(String? action) => switch (action) {
  'copy' || 'copy-spoilers' => CupertinoIcons.doc_on_doc,
  'select' => CupertinoIcons.selection_pin_in_out,
  'reply' => CupertinoIcons.arrowshape_turn_up_left,
  'thread' => CupertinoIcons.bubble_left_bubble_right,
  'react' => CupertinoIcons.smiley,
  'edit' => CupertinoIcons.pencil,
  'forward' => CupertinoIcons.arrowshape_turn_up_right,
  'pins' => CupertinoIcons.pin,
  'member-safety' || 'verify-user' => CupertinoIcons.person,
  'security' => CupertinoIcons.lock,
  'report' => CupertinoIcons.flag,
  'redact' => CupertinoIcons.trash,
  'more' => CupertinoIcons.ellipsis_circle,
  'back' => CupertinoIcons.chevron_back,
  _ =>
    (action ?? '').startsWith('retry')
        ? CupertinoIcons.refresh
        : CupertinoIcons.info_circle,
};
