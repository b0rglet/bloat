// Keep these presentation helpers independent of the SDK. Room resolution,
// membership and federated routing go through the account's Matrix backend.
String? matrixPermalink(String value) {
  if (value.length > 4096) return null;
  if (_fullAddress.hasMatch(value)) {
    return 'https://matrix.to/#/${Uri.encodeComponent(value)}';
  }
  final uri = Uri.tryParse(value);
  if (uri == null) return null;
  if (uri.scheme == 'matrix') return value;
  if (uri.scheme != 'https' || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    return null;
  }
  final fragment = uri.fragment;
  final String target;
  if (uri.host == 'matrix.to' &&
      uri.port == 443 &&
      uri.path == '/' &&
      fragment.startsWith('/')) {
    target = fragment;
  } else if (fragment.startsWith('/room/') && _elementRoomLink(fragment)) {
    target = fragment.substring('/room'.length);
  } else {
    return null;
  }

  // Element can append client-view parameters. Only via belongs to the
  // matrix.to routing query. Keep repeated hints and their original encoding.
  final query = target.indexOf('?');
  if (query < 0) return 'https://matrix.to/#$target';
  final via = target
      .substring(query + 1)
      .split('&')
      .where((part) => part.startsWith('via='))
      .join('&');
  return 'https://matrix.to/#${target.substring(0, query)}${via.isEmpty ? '' : '?$via'}';
}

// Self-hosted Element instances can live on any HTTPS host, port or subpath.
// A generic web app may also use #/room/, so require Matrix identifiers.
bool _elementRoomLink(String fragment) {
  final parts = fragment.substring('/room/'.length).split('?').first.split('/');
  if (parts.last.isEmpty) parts.removeLast();
  if (parts.isEmpty || parts.length > 2) return false;
  try {
    final room = Uri.decodeComponent(parts.first);
    return (room.startsWith('#') && _fullAddress.hasMatch(room) ||
            room.startsWith('!') &&
                (_fullAddress.hasMatch(room) || _opaqueRoom.hasMatch(room))) &&
        (parts.length == 1 || _event.hasMatch(Uri.decodeComponent(parts.last)));
  } on FormatException {
    return false;
  }
}

final _opaqueRoom = RegExp(r'^![A-Za-z0-9_-]+$');
final _event = RegExp(r'^\$[^\s<>]+$');

const _server =
    r'(?:\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*)(?::[0-9]{1,5})?';
const _address = r'[@#!][^\s#@:<>?]+:' + _server;
final _fullAddress = RegExp(
  '^$_address'
  r'$',
);
final matrixTextLink = RegExp(
  r'(?<![\p{L}\p{M}\p{N}_+.@/-])(?:https?://[^\s<>]+|matrix:[^\s<>]+|'
  '$_address)',
  unicode: true,
  caseSensitive: false,
);

final _localPartEnd = RegExp(r'[\s#@:<>?]');
final _serverName = RegExp(_server, unicode: true, caseSensitive: false);

/// The matches of [matrixTextLink] in [text], in order.
///
/// `matrixTextLink.allMatches` retries the address pattern at every sigil and
/// rescans the rest of the run each time, so untrusted text such as a long run
/// of "!" costs quadratic time on the UI thread. This scan reads each run once
/// and tries an address only where its local part ends in a colon and a server
/// name. A web or matrix: link cannot fail after a long scan.
Iterable<Match> matrixTextLinks(String text) sync* {
  var stop = -1; // First index after the current sigil that ends a local part.
  var server = false; // Whether a colon and a server name start at [stop].
  for (var i = 0; i < text.length; i++) {
    switch (text.codeUnitAt(i)) {
      case 0x21 || 0x23 || 0x40: // ! # @
        if (stop <= i) {
          stop = text.indexOf(_localPartEnd, i + 1);
          if (stop < 0) stop = text.length;
          server =
              stop < text.length &&
              text.codeUnitAt(stop) == 0x3a &&
              _serverName.matchAsPrefix(text, stop + 1) != null;
        }
        if (!server || stop == i + 1) continue;
      case 0x48 || 0x68 || 0x4d || 0x6d: // H h M m
        break;
      default:
        continue;
    }
    final match = matrixTextLink.matchAsPrefix(text, i);
    if (match == null) continue;
    yield match;
    i = match.end - 1;
  }
}

final _userId = RegExp(r'^@[^:\s<>]+:' + _server + r'$');
String? matrixMentionUser(String permalink) {
  final uri = Uri.tryParse(permalink);
  if (uri == null) return null;
  String? encoded;
  if (uri.scheme == 'matrix') {
    final parts = uri.path
        .replaceFirst(RegExp(r'^/'), '')
        .replaceFirst(RegExp(r'/$'), '')
        .split('/');
    if (parts.length == 2 && (parts.first == 'u' || parts.first == 'user')) {
      encoded = '@${parts.last}';
    }
  } else if (uri.host == 'matrix.to') {
    final id = uri.fragment.split('?').first.replaceFirst(RegExp(r'/$'), '');
    if (id.startsWith('/')) encoded = id.substring(1);
  }
  if (encoded == null || encoded.contains('/')) return null;
  try {
    final id = Uri.decodeComponent(encoded);
    return _userId.hasMatch(id) ? id : null;
  } on FormatException {
    return null;
  }
}

/// The room alias or ID that a Matrix permalink opens, decoded, or null for a
/// user link or a link this parser does not recognize. `matrix:` URIs name an
/// alias with `r` or its long form `room`, as the backend's router reads them.
String? matrixLinkRoom(String permalink) {
  final uri = Uri.tryParse(permalink);
  if (uri == null) return null;
  String? room;
  if (uri.scheme == 'matrix') {
    final parts = uri.path.replaceFirst(RegExp(r'^/'), '').split('/');
    if (parts.length >= 2) {
      final sigil = switch (parts.first) {
        'r' || 'room' => '#',
        'roomid' => '!',
        _ => null,
      };
      if (sigil != null) room = '$sigil${parts[1]}';
    }
  } else if (uri.host == 'matrix.to') {
    final path = uri.fragment.split('?').first;
    if (path.startsWith('/')) room = path.substring(1).split('/').first;
  }
  if (room == null) return null;
  try {
    room = Uri.decodeComponent(room);
  } on FormatException {
    return null;
  }
  return (room.startsWith('#') || room.startsWith('!')) && room.length > 1
      ? room
      : null;
}
