import 'dart:convert';

/// Persistence identities are kept exactly or declined, never shortened.
/// These bounds mirror the existing readers, including their string/UTF-8 units.
class IdentityBounds {
  const IdentityBounds(this.codeUnits, this.utf8Bytes);
  final int codeUnits, utf8Bytes;
  bool accepts(String value, {bool allowEmpty = false}) =>
      (allowEmpty || value.isNotEmpty) &&
      value.length <= codeUnits &&
      utf8.encode(value).length <= utf8Bytes;
  bool acceptsOptional(String? value, {bool allowEmpty = false}) =>
      value == null || accepts(value, allowEmpty: allowEmpty);
}

const timelineIdentityBounds = IdentityBounds(512, 2048);
const compositionIdentityBounds = IdentityBounds(4096, 4096);
const threadIdentityBounds = IdentityBounds(4096, 16384);
// Only draft keys have this per-key reader bound. Other workspace maps limit
// their full serialized size, including room/thread keys, during admission.
const workspaceKeyBounds = IdentityBounds(4096, 4096);

String? persistableTimelineIdentity(String? value) =>
    value != null && timelineIdentityBounds.accepts(value) ? value : null;
