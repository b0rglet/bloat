import 'package:url_launcher/url_launcher.dart';

import '../app/native_widgets.dart';

/// Message content may open web destinations, never files or app commands.
Uri? externalWebUri(String value) {
  if (value.length > 8192 || RegExp(r'[\x00-\x20\x7f]').hasMatch(value)) {
    return null;
  }
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !const {'https', 'http'}.contains(uri.scheme.toLowerCase()) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri;
}

Future<void> openExternalWebLink(BuildContext context, String value) async {
  final uri = externalWebUri(value);
  try {
    if (uri == null ||
        !await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      throw StateError('Web link unavailable');
    }
  } catch (_) {
    if (context.mounted) {
      showBloatNotice(context, 'Could not open this web link.');
    }
  }
}
