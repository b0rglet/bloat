// Creates/reuses Bloat's private local signing identity in an OS keychain.
// Public Security APIs only. The private key is generated there, marked
// non-extractable, and never exported. No certificate trust settings change.
import Foundation
import Security
import CryptoKit

private let identityLabel = "Bloat Local Development Signing"

private struct SetupFailure: Error, CustomStringConvertible {
  let description: String
}

private func check(_ status: OSStatus, _ operation: String) throws {
  guard status == errSecSuccess else {
    throw SetupFailure(description: "\(operation) failed (OSStatus \(status)).")
  }
}

// Only public certificate data is encoded here. Cryptography stays in Security.
private enum CertificateDER {
  static func value(_ tag: UInt8, _ contents: Data) -> Data {
    var length = Data()
    if contents.count < 128 {
      length.append(UInt8(contents.count))
    } else {
      var count = contents.count
      var bytes = [UInt8]()
      while count > 0 {
        bytes.insert(UInt8(count & 255), at: 0)
        count >>= 8
      }
      length.append(UInt8(0x80 | bytes.count))
      length.append(contentsOf: bytes)
    }
    return Data([tag]) + length + contents
  }

  static func sequence(_ parts: Data...) -> Data {
    value(0x30, parts.reduce(Data(), +))
  }
  static func oid(_ bytes: [UInt8]) -> Data { value(0x06, Data(bytes)) }
  static func bits(_ bytes: Data) -> Data { value(0x03, Data([0]) + bytes) }
  static func date(_ date: Date) -> Data {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let generalized = calendar.component(.year, from: date) >= 2050
    let format = DateFormatter()
    format.calendar = calendar
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = calendar.timeZone
    format.dateFormat = generalized ? "yyyyMMddHHmmss'Z'" : "yyMMddHHmmss'Z'"
    return value(generalized ? 0x18 : 0x17, Data(format.string(from: date).utf8))
  }

  static func make(key: SecKey) throws -> SecCertificate {
    var error: Unmanaged<CFError>?
    guard let publicKey = SecKeyCopyPublicKey(key),
          let publicBytes = SecKeyCopyExternalRepresentation(publicKey, &error) else {
      throw SetupFailure(description: "Could not obtain the signing public key.")
    }
    let algorithm = sequence(oid([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 1, 11]), value(5, Data()))
    let name = sequence(value(0x31, sequence(oid([0x55, 4, 3]), value(0x0c, Data(identityLabel.utf8)))))
    let publicInfo = sequence(
      sequence(oid([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 1, 1]), value(5, Data())),
      bits(publicBytes as Data))
    var serial = Data(count: 16)
    try serial.withUnsafeMutableBytes { bytes in
      try check(SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!), "Certificate serial generation")
    }
    serial[0] &= 0x7f
    serial[0] |= 1
    let critical = value(1, Data([0xff]))
    let extensions = value(0xa3, sequence(
      // Not a CA; digital signatures only; Code Signing extended key usage.
      sequence(oid([0x55, 0x1d, 0x13]), critical, value(4, sequence())),
      sequence(oid([0x55, 0x1d, 0x0f]), critical, value(4, value(3, Data([7, 0x80])))),
      sequence(oid([0x55, 0x1d, 0x25]), value(4, sequence(oid([0x2b, 6, 1, 5, 5, 7, 3, 3]))))
    ))
    let now = Date()
    let body = sequence(value(0xa0, value(2, Data([2]))), value(2, serial), algorithm, name,
      sequence(date(now.addingTimeInterval(-300)), date(now.addingTimeInterval(10 * 365 * 86400))),
      name, publicInfo, extensions)
    guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, body as CFData, &error),
          let certificate = SecCertificateCreateWithData(nil, sequence(body, algorithm, bits(signature as Data)) as CFData) else {
      throw SetupFailure(description: "Could not create the local signing certificate.")
    }
    return certificate
  }
}

private func fingerprint(_ certificate: SecCertificate) -> String {
  // SHA-1 is codesign's certificate selector, not this certificate's signature.
  Insecure.SHA1.hash(data: SecCertificateCopyData(certificate) as Data)
    .map { String(format: "%02X", $0) }.joined()
}

private func requireNonExtractable(_ key: SecKey) throws {
  guard let attributes = SecKeyCopyAttributes(key) as? [String: Any],
        attributes[kSecAttrIsExtractable as String] as? Bool == false else {
    throw SetupFailure(description: "The local signing key must be non-extractable.")
  }
}

private func removeCreated(_ query: [CFString: Any], operation: String) {
  let status = SecItemDelete(query as CFDictionary)
  if status != errSecSuccess && status != errSecItemNotFound {
    fputs("\(operation) cleanup failed (OSStatus \(status)); newly created signing material may remain.\n", stderr)
  }
}

private func existingIdentity(in keychain: SecKeychain) throws -> SecIdentity? {
  var result: CFTypeRef?
  let status = SecItemCopyMatching([
    // Legacy macOS identity searches do not reliably filter certificate labels.
    // Select the certificate first, then resolve only its matching private key.
    kSecClass: kSecClassCertificate,
    kSecAttrLabel: identityLabel,
    kSecMatchSearchList: [keychain],
    kSecReturnRef: true,
    kSecMatchLimit: kSecMatchLimitAll,
  ] as CFDictionary, &result)
  if status == errSecItemNotFound { return nil }
  try check(status, "Local identity lookup")
  guard let certificates = result as? [SecCertificate], certificates.count == 1 else {
    throw SetupFailure(description: "More than one Bloat local signing identity exists; select the intended certificate before continuing.")
  }
  let certificate = certificates[0]
  guard SecCertificateCopySubjectSummary(certificate) as String? == identityLabel else {
    throw SetupFailure(description: "The local signing certificate has an unexpected subject.")
  }
  var identity: SecIdentity?
  let identityStatus = SecIdentityCreateWithCertificate(keychain, certificate, &identity)
  if identityStatus == errSecItemNotFound { return nil }
  try check(identityStatus, "Local key pair lookup")
  return identity
}

private func ensureIdentity(in keychain: SecKeychain, expected: String?) throws -> (fingerprint: String, created: Bool) {
  if let identity = try existingIdentity(in: keychain) {
    var certificate: SecCertificate?, key: SecKey?
    try check(SecIdentityCopyCertificate(identity, &certificate), "Local certificate lookup")
    let actual = fingerprint(certificate!)
    guard expected == nil || expected == actual else {
      throw SetupFailure(description: "The local signing identity differs from the configured signer; existing material was preserved.")
    }
    try check(SecIdentityCopyPrivateKey(identity, &key), "Local key lookup")
    try requireNonExtractable(key!)
    return (actual, false)
  }
  guard expected == nil else {
    throw SetupFailure(description: "The configured local signing identity is missing; restore it before running setup. No replacement was created.")
  }
  // Never silently replace a partial identity and change the app's identity.
  for kind in [kSecClassKey, kSecClassCertificate] {
    let status = SecItemCopyMatching([
      kSecClass: kind, kSecAttrLabel: identityLabel,
      kSecMatchSearchList: [keychain], kSecMatchLimit: kSecMatchLimitOne,
    ] as CFDictionary, nil)
    guard status == errSecItemNotFound else {
      try check(status, "Existing local signing material lookup")
      throw SetupFailure(description: "Incomplete Bloat local signing material already exists; it has been preserved.")
    }
  }

  var signer: SecTrustedApplication?, creator: SecTrustedApplication?
  try check(SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &signer), "Signing tool identification")
  try check(SecTrustedApplicationCreateFromPath(nil, &creator), "Setup tool identification")
  var access: SecAccess?
  try check(SecAccessCreate(identityLabel as CFString, [signer!, creator!] as CFArray, &access), "Local key access policy")
  var error: Unmanaged<CFError>?
  guard let key = SecKeyCreateRandomKey([
    kSecAttrKeyType: kSecAttrKeyTypeRSA,
    kSecAttrKeySizeInBits: 2048,
    kSecUseKeychain: keychain,
    kSecAttrIsPermanent: true,
    kSecAttrLabel: identityLabel,
    kSecAttrAccess: access!,
    kSecAttrIsExtractable: false,
  ] as CFDictionary, &error) else {
    throw SetupFailure(description: "Could not generate the local signing key in Keychain.")
  }
  var installedCertificate: SecCertificate?
  var complete = false
  defer {
    if !complete {
      // Only newly generated objects are removed. Existing identities and app
      // credentials are never modified, even if setup fails.
      if let certificate = installedCertificate {
        if let serial = SecCertificateCopySerialNumberData(certificate, nil), CFDataGetLength(serial) > 0,
           let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate), CFDataGetLength(issuer) > 0 {
          removeCreated([kSecClass: kSecClassCertificate,
            kSecAttrSerialNumber: serial, kSecAttrIssuer: issuer,
            kSecMatchSearchList: [keychain]], operation: "Local certificate")
        } else {
          fputs("Could not identify the newly created certificate for cleanup.\n", stderr)
        }
      }
      // The legacy keychain stores both halves of the generated pair. Match
      // their unique public-key hash, not the user-facing label. Reference-list
      // deletion can report success without removing these legacy key objects.
      if let attributes = SecKeyCopyAttributes(key) as? [String: Any],
         let applicationLabel = attributes[kSecAttrApplicationLabel as String] as? Data,
         !applicationLabel.isEmpty {
        removeCreated([kSecClass: kSecClassKey, kSecAttrApplicationLabel: applicationLabel,
          kSecMatchLimit: kSecMatchLimitAll, kSecMatchSearchList: [keychain]], operation: "Local key pair")
      } else {
        fputs("Could not identify the newly generated key pair for cleanup.\n", stderr)
      }
    }
  }
  try requireNonExtractable(key)
  let certificate = try CertificateDER.make(key: key)
  try check(SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: certificate,
    kSecAttrLabel: identityLabel, kSecUseKeychain: keychain] as CFDictionary, nil), "Local certificate installation")
  installedCertificate = certificate
  var identity: SecIdentity?
  try check(SecIdentityCreateWithCertificate(keychain, certificate, &identity), "Local identity validation")
  // The Dart setup wrapper holds the desktop build lock. Also detect direct
  // concurrent helper invocations before publishing a selected identity.
  guard let installed = try existingIdentity(in: keychain) else {
    throw SetupFailure(description: "The newly created local identity was not retained.")
  }
  var installedPublic: SecCertificate?
  try check(SecIdentityCopyCertificate(installed, &installedPublic), "Installed identity lookup")
  guard fingerprint(installedPublic!) == fingerprint(certificate) else {
    throw SetupFailure(description: "The local signing identity changed during setup.")
  }
  complete = true
  return (fingerprint(certificate), true)
}

do {
  let arguments = Array(CommandLine.arguments.dropFirst())
  let usage = "Usage: macos-local-signing [--keychain PATH] [--expected-fingerprint SHA1]"
  var path: String?, expected: String?
  var index = 0
  while index < arguments.count {
    guard index + 1 < arguments.count else { throw SetupFailure(description: usage) }
    let value = arguments[index + 1]
    switch arguments[index] {
    case "--keychain":
      guard path == nil, !value.isEmpty else { throw SetupFailure(description: usage) }
      path = value
    case "--expected-fingerprint":
      let fingerprint = value.uppercased()
      guard expected == nil, fingerprint.utf8.count == 40,
        fingerprint.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x46).contains($0) }) else {
        throw SetupFailure(description: usage)
      }
      expected = fingerprint
    default: throw SetupFailure(description: usage)
    }
    index += 2
  }
  var keychain: SecKeychain?
  if let path {
    try check(SecKeychainOpen(path, &keychain), "Selected keychain opening")
  } else {
    try check(SecKeychainCopyDefault(&keychain), "Default keychain opening")
  }
  // Fail clearly if the keychain is locked instead of creating surprise UI.
  try check(SecKeychainSetUserInteractionAllowed(false), "Noninteractive setup")
  let identity = try ensureIdentity(in: keychain!, expected: expected)
  let result = try JSONSerialization.data(withJSONObject: [
    "fingerprint": identity.fingerprint, "created": identity.created, "label": identityLabel,
  ], options: [.sortedKeys])
  print(String(decoding: result, as: UTF8.self))
} catch {
  fputs("\(error)\n", stderr)
  exit(1)
}
