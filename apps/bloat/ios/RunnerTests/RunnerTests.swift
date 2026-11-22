import Darwin
import Foundation
import Testing

struct RunnerTests {
  @Test func bundledMatrixFrameworkLoads() throws {
    let frameworks = try #require(Bundle.main.privateFrameworksURL)
    let library = frameworks.appendingPathComponent("bloat_core.framework/bloat_core")
    let handle = try #require(dlopen(library.path, RTLD_NOW | RTLD_LOCAL))
    defer { dlclose(handle) }
    #expect(dlsym(handle, "bloat_abi_version") != nil)
  }
}
