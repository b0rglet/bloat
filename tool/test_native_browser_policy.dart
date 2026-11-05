// No Accessibility/AppKit imports, browser launch, accounts, or permission prompts.
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/desktop_acceptance.dart';
import 'lib/native_browser_policy.dart';
import 'lib/tool_runtime.dart';

void main() {
  test('owned fixture URLs produce exact issuer and upstream origins', () {
    expect(
      nativeBrowserOrigins(
        issuer: 'https://127.0.0.1:41231/',
        identityProvider: 'http://127.0.0.1:41232/realms/bloat',
      ),
      ['https://127.0.0.1:41231', 'http://127.0.0.1:41232'],
    );
    expect(
      nativeBrowserOrigins(
        issuer: 'http://127.0.0.1:41231/',
        identityProvider: 'http://127.0.0.1:41231/',
      ),
      ['http://127.0.0.1:41231'],
    );
  });

  test('fixture origin configuration rejects ambiguous or external URLs', () {
    for (final invalid in [
      'https://example.invalid:41231/',
      'http://localhost:41231/',
      'http://127.0.0.2:41231/',
      'http://[::1]:41231/',
      'ftp://127.0.0.1:41231/',
      'http://user:password@127.0.0.1:41231/',
      'http://127.0.0.1/',
      'http://127.0.0.1:0/',
      'http://127.0.0.1:65536/',
      'http://127.0.0.1:41231/?redirect=other',
      'http://127.0.0.1:41231/#fragment',
    ]) {
      expect(
        () => nativeBrowserOrigins(
          issuer: invalid,
          identityProvider: 'http://127.0.0.1:41232/',
        ),
        throwsA(isA<ToolFailure>()),
        reason: invalid,
      );
    }
  });

  test('Foundation policy accepts only exact configured origins', () async {
    await withTemporaryDirectory('bloat-browser-policy-test-', (root) async {
      // Compile the same Foundation-only source used by the real driver. This
      // executable cannot import AX/AppKit or interact with the desktop.
      final source = File('$root/check.swift');
      await source.writeAsString('''
import Foundation
@main enum CheckPolicy {
  static func main() {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let cases = try! JSONSerialization.jsonObject(with: data) as! [[String: Any]]
    let result = cases.map { item -> [String: Any] in
      let policy = NativeBrowserPolicy(configured: item["origins"])
      let urls = item["urls"] as! [String]
      return ["valid": policy != nil, "matches": urls.map { value in
        guard let url = URL(string: value) else { return false }
        return policy?.contains(url) == true
      }]
    }
    FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: result))
  }
}
''');
      final executable = '$root/check';
      await command([
        'xcrun',
        'swiftc',
        atRoot('tool/native_browser_policy.swift'),
        source.path,
        '-o',
        executable,
      ]);
      final origins = nativeBrowserOrigins(
        issuer: 'https://127.0.0.1:41231/',
        identityProvider: 'http://127.0.0.1:41232/realms/bloat',
      );
      final cases = <Map<String, Object?>>[
        {
          'origins': origins,
          'urls': [
            'https://127.0.0.1:41231/_tuwunel/oidc/_complete?request=disposable',
            'http://127.0.0.1:41232/realms/bloat/login-actions/authenticate',
            'https://127.0.0.1:41232/',
            'http://127.0.0.1:41231/',
            'http://127.0.0.1:41233/',
            'http://localhost:41232/',
            'http://127.0.0.2:41232/',
            'http://user@127.0.0.1:41232/',
            'https://example.invalid:41231/',
          ],
        },
        for (final invalid in <Object?>[
          null,
          [],
          ['http://127.0.0.1:41231', 'http://127.0.0.1:41231'],
          [
            'http://127.0.0.1:41231',
            'http://127.0.0.1:41232',
            'http://127.0.0.1:41233',
          ],
          [41231],
          ['http://127.0.0.1:41231/'],
          ['http://127.0.0.1:41231/realms/bloat'],
          ['http://user@127.0.0.1:41231'],
          ['http://localhost:41231'],
          ['http://127.0.0.1:41231?redirect=other'],
          ['http://127.0.0.1:41231#fragment'],
          ['http://127.0.0.1:65536'],
        ])
          {
            'origins': invalid,
            'urls': ['http://127.0.0.1:41231/'],
          },
      ];
      final result = await command([executable], input: jsonEncode(cases));
      final checked = jsonDecode(result.stdout as String) as List;
      expect(checked.first, {
        'valid': true,
        'matches': [
          true,
          true,
          false,
          false,
          false,
          false,
          false,
          false,
          false,
        ],
      });
      for (final invalid in checked.skip(1)) {
        expect(invalid, {
          'valid': false,
          'matches': [false],
        });
      }
    });
  }, skip: !Platform.isMacOS);
}
