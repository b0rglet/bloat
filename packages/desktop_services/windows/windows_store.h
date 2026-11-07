#ifndef DESKTOP_SERVICES_WINDOWS_WINDOWS_STORE_H_
#define DESKTOP_SERVICES_WINDOWS_WINDOWS_STORE_H_

#include "protected_store.h"

namespace desktop_services {

// Win32 adapter. The caller supplies a dedicated private directory on a fixed
// local drive with an existing trusted parent; this does not choose application
// identity or migrate stores.
// Serialize lifecycle and operations on the owner thread. Use ProtectedStore
// for complete transactions; the backend's methods are not a public vault API.
class WindowsStoreBackend final : public ProtectedStoreBackend {
 public:
  explicit WindowsStoreBackend(std::wstring directory);
  ~WindowsStoreBackend() override;
  WindowsStoreBackend(const WindowsStoreBackend&) = delete;
  WindowsStoreBackend& operator=(const WindowsStoreBackend&) = delete;

  // Hold before opening any Matrix/store owner. A second process/engine fails
  // with kBusy and must hand activation to the primary instead of opening data.
  void ClaimPrimaryInstance();
  // Running applications share this lease. An installer holds the same file
  // exclusively while replacing binaries, so a new engine cannot race it.
  std::unique_ptr<StoreLease> HoldApplicationFiles();
  std::unique_ptr<StoreLease> Acquire() override;
  std::optional<StoreBytes> Read() override;
  StoreBytes Protect(const StoreBytes& plaintext) override;
  StoreBytes Unprotect(const StoreBytes& ciphertext) override;
  void Publish(const StoreBytes& ciphertext) override;
  // Current-user DPAPI legacy file; import+receipt precede deletion. Failures
  // preserve both stores. Call before exposing any credential operation.
  void MigrateLegacy(const std::wstring& file);
  std::wstring PrivateDirectory(const std::wstring& leaf);
 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace desktop_services
#endif
