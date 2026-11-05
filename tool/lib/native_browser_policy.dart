import 'tool_runtime.dart';

/// Derive the only eligible origins from the actual owned fixture URLs.
/// The upstream may have a realm path; the Accessibility boundary is its origin.
List<String> nativeBrowserOrigins({
  required String issuer,
  required String identityProvider,
}) {
  String origin(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !const ['http', 'https'].contains(uri.scheme) ||
        uri.host != '127.0.0.1' ||
        uri.userInfo.isNotEmpty ||
        !uri.hasPort ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const ToolFailure(
        'Native browser fixtures require owned loopback URLs.',
      );
    }
    return '${uri.scheme}://127.0.0.1:${uri.port}';
  }

  return {origin(issuer), origin(identityProvider)}.toList(growable: false);
}
