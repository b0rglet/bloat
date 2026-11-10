// Real macOS Keychain/signing integration coverage using disposable keychains.
// All item values are synthetic, interaction is disabled, and private keys are
// never exported. The original search list is restored immediately and at exit.
import Foundation
import Security

struct Failure: Error { let message: String }
func check(_ status: OSStatus, _ message: String) throws {
  if status != errSecSuccess { throw Failure(message: "\(message): \(status)") }
}
func run(_ command: [String], expected: Int32 = 0) throws -> String {
  let child = Process(); child.executableURL = URL(fileURLWithPath: command[0]); child.arguments = Array(command.dropFirst())
  let pipe = Pipe(); child.standardOutput = pipe
  try child.run()
  let data = pipe.fileHandleForReading.readDataToEndOfFile(); child.waitUntilExit()
  guard child.terminationStatus == expected else { throw Failure(message: "Command failed: \(command[0]) status \(child.terminationStatus)") }
  return String(decoding: data, as: UTF8.self)
}
func materialCount(_ kind: CFString, label: String, keychain: SecKeychain) throws -> Int {
  var result: CFTypeRef?
  let status = SecItemCopyMatching([kSecClass: kind, kSecAttrLabel: label,
    kSecMatchSearchList: [keychain], kSecReturnRef: true,
    kSecMatchLimit: kSecMatchLimitAll] as CFDictionary, &result)
  if status == errSecItemNotFound { return 0 }
  try check(status, "count scratch signing material")
  guard let items = result as? [Any] else { throw Failure(message: "unexpected signing material result") }
  return items.count
}
func validate() throws {
  try check(SecKeychainSetUserInteractionAllowed(false), "disable UI")
  let directory = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
  let helper = directory.appendingPathComponent("setup").path
  let path = directory.appendingPathComponent("production-helper-test.keychain-db").path
  var original: CFArray?, keychain: SecKeychain?
  try check(SecKeychainCopySearchList(&original), "read original search list")
  let password = Data(UUID().uuidString.utf8)
  try password.withUnsafeBytes { bytes in
    try check(SecKeychainCreate(path, UInt32(bytes.count), bytes.baseAddress, false, nil, &keychain), "create scratch")
  }
  defer {
    if let keychain { SecKeychainDelete(keychain) }
    if let original { SecKeychainSetSearchList(original) }
  }
  try check(SecKeychainSetSearchList(original!), "restore original search list")
  try check(SecKeychainSetUserInteractionAllowed(false), "disable UI")
  let missingFingerprint = String(repeating: "0", count: 40)
  _ = try run([helper, "--keychain", path, "--expected-fingerprint", missingFingerprint], expected: 1)
  for kind in [kSecClassKey, kSecClassCertificate] {
    guard try materialCount(kind, label: "Bloat Local Development Signing", keychain: keychain!) == 0 else {
      throw Failure(message: "missing configured identity created replacement material")
    }
  }
  let firstText = try run([helper, "--keychain", path])
  let secondText = try run([helper, "--keychain", path])
  let first = try JSONSerialization.jsonObject(with: Data(firstText.utf8)) as! [String: Any]
  let second = try JSONSerialization.jsonObject(with: Data(secondText.utf8)) as! [String: Any]
  guard first["created"] as? Bool == true, second["created"] as? Bool == false,
        let fingerprint = first["fingerprint"] as? String, second["fingerprint"] as? String == fingerprint else {
    throw Failure(message: "idempotence failed")
  }
  let label = first["label"] as! String
  let kinds = [kSecClassKey, kSecClassCertificate]
  let counts = try kinds.map { try materialCount($0, label: label, keychain: keychain!) }
  _ = try run([helper, "--keychain", path, "--expected-fingerprint", missingFingerprint], expected: 1)
  guard try kinds.map({ try materialCount($0, label: label, keychain: keychain!) }) == counts else {
    throw Failure(message: "configured identity mismatch changed existing material")
  }
  let expectedText = try run([helper, "--keychain", path, "--expected-fingerprint", fingerprint.lowercased()])
  let expectedResult = try JSONSerialization.jsonObject(with: Data(expectedText.utf8)) as! [String: Any]
  guard expectedResult["created"] as? Bool == false,
        expectedResult["fingerprint"] as? String == fingerprint else {
    throw Failure(message: "configured identity was not reused")
  }
  var found: CFTypeRef?
  try check(SecItemCopyMatching([kSecClass: kSecClassIdentity, kSecAttrLabel: label,
    kSecMatchSearchList: [keychain!], kSecReturnRef: true] as CFDictionary, &found), "lookup test identity")
  let identity = found as! SecIdentity
  var privateKey: SecKey?
  try check(SecIdentityCopyPrivateKey(identity, &privateKey), "lookup key reference")
  let attrs = SecKeyCopyAttributes(privateKey!)! as NSDictionary
  guard attrs[kSecAttrIsExtractable] as? Bool == false else { throw Failure(message: "private key extractable") }
  var certificate: SecCertificate?
  try check(SecIdentityCopyCertificate(identity, &certificate), "lookup certificate")
  try (SecCertificateCopyData(certificate!) as Data).write(to: directory.appendingPathComponent("production-public.cer"))
  let client = """
  import Foundation
  import Security
  print("first version")
  var keychain: SecKeychain?
  guard SecKeychainOpen(CommandLine.arguments[1], &keychain) == errSecSuccess else { exit(3) }
  SecKeychainSetUserInteractionAllowed(false)
  if CommandLine.arguments[2] == "sign" {
    var result: CFTypeRef?
    guard SecItemCopyMatching([kSecClass: kSecClassIdentity, kSecAttrLabel: CommandLine.arguments[3],
      kSecMatchSearchList: [keychain!], kSecReturnRef: true] as CFDictionary, &result) == errSecSuccess else { exit(5) }
    let identity = result as! SecIdentity
    var privateKey: SecKey?
    guard SecIdentityCopyPrivateKey(identity, &privateKey) == errSecSuccess else { exit(6) }
    var error: Unmanaged<CFError>?
    let signed = SecKeyCreateSignature(privateKey!, .rsaSignatureMessagePKCS1v15SHA256, Data("synthetic".utf8) as CFData, &error)
    print("direct signing allowed=\\(signed != nil)")
    exit(signed == nil ? 4 : 0)
  }
  for item in ["preferences", "accounts", "credentials", "notifications"] {
    let status: OSStatus
    if CommandLine.arguments[2] == "write" {
      status = SecItemAdd([kSecClass: kSecClassGenericPassword,
        kSecAttrService: "BloatSyntheticSigningProbe", kSecAttrAccount: item,
        kSecValueData: Data("synthetic-only".utf8), kSecUseKeychain: keychain!] as CFDictionary, nil)
    } else {
      var result: CFTypeRef?
      status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword,
        kSecAttrService: "BloatSyntheticSigningProbe", kSecAttrAccount: item,
        kSecReturnData: true, kSecMatchSearchList: [keychain!]] as CFDictionary, &result)
    }
    let expected = CommandLine.arguments[2] == "missing" ? errSecItemNotFound : errSecSuccess
    if status != expected { print("status=\\(status)"); exit(4) }
  }
  exit(0)
  """
  let source = directory.appendingPathComponent("production-client.swift")
  let firstBinary = directory.appendingPathComponent("production-first").path
  let secondBinary = directory.appendingPathComponent("production-second").path
  for (text, binary) in [(client, firstBinary), (client.replacingOccurrences(of: "first version", with: "second version"), secondBinary)] {
    try text.write(to: source, atomically: true, encoding: .utf8)
    _ = try run(["/usr/bin/xcrun", "swiftc", source.path, "-o", binary])
    _ = try run(["/usr/bin/codesign", "--force", "--timestamp=none", "--keychain", path,
      "--sign", fingerprint, "--identifier", "dev.slopbot.bloat.signing-probe", binary])
    _ = try run(["/usr/bin/codesign", "--verify", "--strict",
      "-R=identifier \"dev.slopbot.bloat.signing-probe\" and certificate leaf = H\"\(fingerprint)\"", binary])
  }
  guard try Data(contentsOf: URL(fileURLWithPath: firstBinary)) != Data(contentsOf: URL(fileURLWithPath: secondBinary)) else {
    throw Failure(message: "test binary contents unexpectedly same")
  }
  _ = try run([firstBinary, path, "missing"])
  _ = try run([firstBinary, path, "write"])
  _ = try run([firstBinary, path, "read"])
  _ = try run([secondBinary, path, "read"])
  _ = try run([secondBinary, path, "sign", label], expected: 4)
  _ = try run(["/usr/bin/codesign", "--force", "--timestamp=none", "--keychain", path,
    "--sign", fingerprint, "--identifier", "dev.slopbot.bloat.unrelated", secondBinary])
  _ = try run([secondBinary, path, "read"], expected: 4)
  let helperSource = try String(contentsOfFile: "tool/macos_local_signing.swift", encoding: .utf8)
  let alternateSource = directory.appendingPathComponent("alternate-helper.swift")
  let alternateBinary = directory.appendingPathComponent("alternate-helper").path
  try (helperSource + "\nfputs(\"Rebuilt setup fixture\\n\", stderr)\n").write(to: alternateSource, atomically: true, encoding: .utf8)
  _ = try run(["/usr/bin/xcrun", "swiftc", alternateSource.path, "-o", alternateBinary])
  guard try Data(contentsOf: URL(fileURLWithPath: helper)) != Data(contentsOf: URL(fileURLWithPath: alternateBinary)) else {
    throw Failure(message: "rebuilt setup helper contents unexpectedly same")
  }
  let alternateText = try run([alternateBinary, "--keychain", path])
  let alternateResult = try JSONSerialization.jsonObject(with: Data(alternateText.utf8)) as! [String: Any]
  guard alternateResult["created"] as? Bool == false, alternateResult["fingerprint"] as? String == fingerprint else {
    throw Failure(message: "rebuilt setup helper did not reuse existing identity")
  }
  let canaryLabel = "Unrelated signing test identity"
  let canarySource = directory.appendingPathComponent("canary-helper.swift")
  let canaryBinary = directory.appendingPathComponent("canary-helper").path
  try helperSource.replacingOccurrences(of: label, with: canaryLabel).write(to: canarySource, atomically: true, encoding: .utf8)
  _ = try run(["/usr/bin/xcrun", "swiftc", canarySource.path, "-o", canaryBinary])
  for stage in ["key", "certificate"] {
    let failingPath = directory.appendingPathComponent("failure-\(stage).keychain-db").path
    var scratch: SecKeychain?
    try password.withUnsafeBytes { bytes in
      try check(SecKeychainCreate(failingPath, UInt32(bytes.count), bytes.baseAddress, false, nil, &scratch), "create failure scratch")
    }
    defer { if let scratch { SecKeychainDelete(scratch) } }
    try check(SecKeychainSetSearchList(original!), "restore original search list")
    try check(SecItemAdd([kSecClass: kSecClassGenericPassword, kSecAttrService: "unrelated-fixture",
      kSecAttrAccount: "synthetic", kSecValueData: Data("synthetic".utf8), kSecUseKeychain: scratch!] as CFDictionary, nil), "unrelated fixture")
    let canaryBefore = try JSONSerialization.jsonObject(with: Data(run([canaryBinary, "--keychain", failingPath]).utf8)) as! [String: Any]
    for kind in [kSecClassKey, kSecClassCertificate] {
      try check(SecItemCopyMatching([kSecClass: kind, kSecAttrLabel: canaryLabel,
        kSecMatchSearchList: [scratch!]] as CFDictionary, nil), "unrelated key/certificate inserted")
    }
    let marker = stage == "key" ? "  try requireNonExtractable(key)\n  let certificate" : "  installedCertificate = certificate\n"
    let replacement = stage == "key" ? "  throw SetupFailure(description: \"Injected key-stage failure\")\n  try requireNonExtractable(key)\n  let certificate" : "  installedCertificate = certificate\n  throw SetupFailure(description: \"Injected certificate-stage failure\")\n"
    guard helperSource.components(separatedBy: marker).count == 2 else { throw Failure(message: "failure injection marker drift") }
    let failedSource = directory.appendingPathComponent("failure-\(stage).swift")
    try helperSource.replacingOccurrences(of: marker, with: replacement).write(to: failedSource, atomically: true, encoding: .utf8)
    let failedBinary = directory.appendingPathComponent("failure-\(stage)").path
    _ = try run(["/usr/bin/xcrun", "swiftc", failedSource.path, "-o", failedBinary])
    _ = try run([failedBinary, "--keychain", failingPath], expected: 1)
    for kind in [kSecClassKey, kSecClassCertificate] {
      let status = SecItemCopyMatching([kSecClass: kind, kSecAttrLabel: label,
        kSecMatchSearchList: [scratch!]] as CFDictionary, nil)
      guard status == errSecItemNotFound else { throw Failure(message: "\(stage) left signing item: \(status)") }
    }
    try check(SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: "unrelated-fixture",
      kSecAttrAccount: "synthetic", kSecMatchSearchList: [scratch!]] as CFDictionary, nil), "unrelated item retained")
    for kind in [kSecClassKey, kSecClassCertificate] {
      try check(SecItemCopyMatching([kSecClass: kind, kSecAttrLabel: canaryLabel,
        kSecMatchSearchList: [scratch!]] as CFDictionary, nil), "unrelated key/certificate retained")
    }
    let canaryAfter = try JSONSerialization.jsonObject(with: Data(run([canaryBinary, "--keychain", failingPath]).utf8)) as! [String: Any]
    guard canaryAfter["created"] as? Bool == false,
          canaryBefore["fingerprint"] as? String == canaryAfter["fingerprint"] as? String else {
      throw Failure(message: "unrelated complete signing identity was not preserved")
    }
    print("Failure cleanup passed: \(stage)")
  }
  _ = try run(["/usr/bin/codesign", "--force", "--timestamp=none", "--sign", "-",
    "--identifier", "dev.slopbot.bloat.signing-probe", secondBinary])
  _ = try run([secondBinary, path, "read"], expected: 4)
  print("PASS: nonextractable Keychain key; missing/mismatched configured identities preserved without replacement; idempotent setup across helper rebuilds; fresh-install writes, relaunch and rebuilt-app reads of four synthetic records without UI; different app ID, ad-hoc identity and direct signing denied; injected failures remove only new material.")
}
do { try validate() } catch { fputs("\(error)\n", stderr); exit(1) }
