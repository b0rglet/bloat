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
