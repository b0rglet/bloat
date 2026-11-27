#ifndef DESKTOP_SERVICES_WINDOWS_PROTECTED_STORE_H_
#define DESKTOP_SERVICES_WINDOWS_PROTECTED_STORE_H_

#include <cstdint>
#include <exception>
#include <memory>
#include <map>
#include <optional>
#include <string>
#include <vector>

namespace desktop_services {

using StoreBytes = std::vector<std::uint8_t>;
enum class StoreError { kUnavailable, kBusy, kNotOwner, kCorrupt, kLimit, kInvalid };

// Error text never includes a path, key, plaintext, or an OS diagnostic.
class StoreFailure final : public std::exception {
 public:
  explicit StoreFailure(StoreError code) : code_(code) {}
  StoreError code() const { return code_; }
  const char* what() const noexcept override;
 private:
  StoreError code_;
};

struct StoreLease { virtual ~StoreLease() = default; };

// The production implementation uses OS protection only. Test substitutes
// belong in test targets; no plaintext fallback is provided by this library.
class ProtectedStoreBackend {
 public:
  virtual ~ProtectedStoreBackend() = default;
  virtual std::unique_ptr<StoreLease> Acquire() = 0;
  virtual std::optional<StoreBytes> Read() = 0;
  virtual StoreBytes Protect(const StoreBytes& plaintext) = 0;
  virtual StoreBytes Unprotect(const StoreBytes& ciphertext) = 0;
  // Publish only complete protected bytes. A failed/uncertain publication
  // must leave a complete old or new committed value, never truncate it.
  virtual void Publish(const StoreBytes& ciphertext) = 0;
};

// Generic opaque keys/values; account records and archive policy stay in Bloat.
// Each operation reloads under one exclusive lease. There is no cached map
// that could overwrite a newer transaction after a failed write.
class ProtectedStore {
 public:
  static constexpr std::size_t kMaxEntries = 4096;
  static constexpr std::size_t kMaxKey = 1024;
  static constexpr std::size_t kMaxValue = 1024 * 1024;
  static constexpr std::size_t kMaxPlaintext = 16 * 1024 * 1024;
  static constexpr std::size_t kMaxCiphertext = kMaxPlaintext + 64 * 1024;
  explicit ProtectedStore(ProtectedStoreBackend& backend) : backend_(backend) {}
  std::optional<std::string> Get(const std::string& key);
  void Put(const std::string& key, const std::string& value);
  // Commit several values in one transaction: all of them or none. Nothing is
  // published when every value is already stored.
  void PutAll(const std::map<std::string, std::string>& values);
  // Removing the last key commits an empty protected map instead of removing
  // the file. An old staging file is never a recovery copy of a deleted key.
  void Erase(const std::string& key);
  // Commit a legacy import and its receipt together. A matching receipt means
  // cleanup may be retried, never that deleted records should be imported again.
  void Import(const std::map<std::string, std::string>& values,
              const std::string& receipt_key, const std::string& receipt);
 private:
  void Change(const std::string& key, const std::string* value);
  ProtectedStoreBackend& backend_;
};

// Used for temporary native plaintext and abandoned authentication URLs.
void Wipe(void* data, std::size_t size) noexcept;

}  // namespace desktop_services
#endif
