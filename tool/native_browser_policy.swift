// Exact origin boundary shared by the Accessibility driver and headless tests.
// Only URLs supplied by the two owned loopback fixture servers are eligible.
import Foundation

struct NativeBrowserOrigin: Hashable {
  let scheme: String
  let port: Int

  init?(configured value: String) {
    guard let parts = URLComponents(string: value),
      let scheme = parts.scheme, ["http", "https"].contains(scheme),
      parts.host == "127.0.0.1", let port = parts.port, (1...65535).contains(port),
      parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
      parts.path.isEmpty,
      value == "\(scheme)://127.0.0.1:\(port)" else { return nil }
    self.scheme = scheme
    self.port = port
  }

  func contains(_ url: URL) -> Bool {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme == scheme, parts.host == "127.0.0.1",
      parts.user == nil, parts.password == nil else { return false }
    return (parts.port ?? (scheme == "https" ? 443 : 80)) == port
  }
}

struct NativeBrowserPolicy {
  let origins: Set<NativeBrowserOrigin>

  init?(configured value: Any?) {
    guard let values = value as? [String], (1...2).contains(values.count) else { return nil }
    let parsed = values.compactMap { NativeBrowserOrigin(configured: $0) }
    guard parsed.count == values.count, Set(parsed).count == values.count else { return nil }
    origins = Set(parsed)
  }

  func contains(_ url: URL) -> Bool { origins.contains { $0.contains(url) } }
}
