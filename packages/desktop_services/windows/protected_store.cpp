#include "protected_store.h"

#include <algorithm>
#include <map>
#include <utility>

namespace desktop_services {
void Wipe(void* data, std::size_t size) noexcept {
  auto* bytes = static_cast<volatile unsigned char*>(data);
  while (size-- != 0) *bytes++ = 0;
}

const char* StoreFailure::what() const noexcept {
  switch (code_) {
    case StoreError::kBusy: return "Secure storage is in use.";
    case StoreError::kNotOwner: return "Secure storage requires primary ownership.";
    case StoreError::kCorrupt: return "Secure storage could not be decoded; data was preserved.";
    case StoreError::kLimit: return "Secure storage exceeds its supported limits.";
    case StoreError::kInvalid: return "Invalid secure storage request.";
    case StoreError::kUnavailable: return "Secure storage is unavailable; retry after resolving access.";
  }
  return "Secure storage operation failed.";
}

namespace {
struct Plaintext {
  StoreBytes bytes;
  ~Plaintext() { Wipe(bytes.data(), bytes.size()); }
};
struct Records {
  std::map<std::string, std::string> entries;
  ~Records() {
    for (auto& entry : entries) Wipe(entry.second.data(), entry.second.size());
  }
};

void ValidateKey(const std::string& key) {
  if (key.empty() || key.size() > ProtectedStore::kMaxKey ||
      key.find('\0') != std::string::npos) throw StoreFailure(StoreError::kInvalid);
}

void Append32(StoreBytes& bytes, std::uint32_t value) {
  for (int shift = 0; shift != 32; shift += 8) {
    bytes.push_back(static_cast<std::uint8_t>(value >> shift));
  }
}

class Reader {
 public:
  explicit Reader(const StoreBytes& bytes) : bytes_(bytes) {}
  std::uint32_t Word() {
    if (bytes_.size() - offset_ < 4) throw StoreFailure(StoreError::kCorrupt);
    std::uint32_t value = 0;
    for (int shift = 0; shift != 32; shift += 8) {
      value |= static_cast<std::uint32_t>(bytes_[offset_++]) << shift;
    }
    return value;
  }
  std::string Text(std::size_t limit) {
    const auto size = Word();
    if (size > limit || size > bytes_.size() - offset_) {
      throw StoreFailure(StoreError::kCorrupt);
    }
    std::string value(reinterpret_cast<const char*>(bytes_.data() + offset_), size);
    offset_ += size;
    return value;
  }
  bool Done() const { return offset_ == bytes_.size(); }
 private:
  const StoreBytes& bytes_;
  std::size_t offset_ = 0;
};

void Load(ProtectedStoreBackend& backend, Records& records) {
  auto read = backend.Read();
  if (!read) return;
  // A backend whose OS service protects the records returns them unchanged,
  // so the protected bytes may be plaintext too.
  const Plaintext encrypted{std::move(*read)};
  if (encrypted.bytes.empty() || encrypted.bytes.size() > ProtectedStore::kMaxCiphertext) {
    throw StoreFailure(StoreError::kCorrupt);
  }
  Plaintext plain{backend.Unprotect(encrypted.bytes)};
  if (plain.bytes.size() > ProtectedStore::kMaxPlaintext) {
    throw StoreFailure(StoreError::kCorrupt);
  }
  Reader reader(plain.bytes);
  // DSV1 followed by count and length-prefixed byte strings, little endian.
  if (reader.Word() != 0x31565344) throw StoreFailure(StoreError::kCorrupt);
  const auto count = reader.Word();
  if (count > ProtectedStore::kMaxEntries) throw StoreFailure(StoreError::kCorrupt);
  for (std::uint32_t i = 0; i != count; ++i) {
    auto key = reader.Text(ProtectedStore::kMaxKey);
    auto value = reader.Text(ProtectedStore::kMaxValue);
    if (key.empty() || key.find('\0') != std::string::npos || records.entries.count(key)) {
      Wipe(value.data(), value.size());
      throw StoreFailure(StoreError::kCorrupt);
    }
    records.entries.emplace(std::move(key), std::move(value));
  }
  if (!reader.Done()) throw StoreFailure(StoreError::kCorrupt);
}

void Save(ProtectedStoreBackend& backend, const Records& records) {
  if (records.entries.size() > ProtectedStore::kMaxEntries) throw StoreFailure(StoreError::kLimit);
  std::size_t size = 8;
  for (const auto& entry : records.entries) {
    const auto addition = 8 + entry.first.size() + entry.second.size();
    if (addition > ProtectedStore::kMaxPlaintext - size) throw StoreFailure(StoreError::kLimit);
    size += addition;
  }
  Plaintext plain;
  plain.bytes.reserve(size);
  Append32(plain.bytes, 0x31565344);
  Append32(plain.bytes, static_cast<std::uint32_t>(records.entries.size()));
  for (const auto& entry : records.entries) {
    Append32(plain.bytes, static_cast<std::uint32_t>(entry.first.size()));
    plain.bytes.insert(plain.bytes.end(), entry.first.begin(), entry.first.end());
    Append32(plain.bytes, static_cast<std::uint32_t>(entry.second.size()));
    plain.bytes.insert(plain.bytes.end(), entry.second.begin(), entry.second.end());
  }
  const Plaintext protected_bytes{backend.Protect(plain.bytes)};
  if (protected_bytes.bytes.empty() ||
      protected_bytes.bytes.size() > ProtectedStore::kMaxCiphertext) {
    throw StoreFailure(StoreError::kLimit);
  }
  backend.Publish(protected_bytes.bytes);
}
}  // namespace

std::optional<std::string> ProtectedStore::Get(const std::string& key) {
  ValidateKey(key);
  const auto lease = backend_.Acquire();
  if (!lease) throw StoreFailure(StoreError::kNotOwner);
  Records records;
  Load(backend_, records);
  const auto found = records.entries.find(key);
  if (found == records.entries.end()) return std::nullopt;
  return found->second;
}

void ProtectedStore::Put(const std::string& key, const std::string& value) {
  ValidateKey(key);
  if (value.size() > kMaxValue) throw StoreFailure(StoreError::kLimit);
  Change(key, &value);
}
void ProtectedStore::Erase(const std::string& key) { ValidateKey(key); Change(key, nullptr); }

void ProtectedStore::PutAll(const std::map<std::string, std::string>& values) {
  for (const auto& value : values) {
    ValidateKey(value.first);
    if (value.second.size() > kMaxValue) throw StoreFailure(StoreError::kLimit);
  }
  const auto lease = backend_.Acquire();
  if (!lease) throw StoreFailure(StoreError::kNotOwner);
  Records records;
  Load(backend_, records);  // Fail before writing if existing data is unreadable.
  bool changed = false;
  for (const auto& value : values) {
    const auto found = records.entries.find(value.first);
    if (found != records.entries.end()) {
      if (found->second == value.second) continue;
      Wipe(found->second.data(), found->second.size());
      records.entries.erase(found);
    }
    records.entries.emplace(value);
    changed = true;
  }
  if (changed) Save(backend_, records);
}

void ProtectedStore::Import(const std::map<std::string, std::string>& values,
                            const std::string& receipt_key, const std::string& receipt) {
  ValidateKey(receipt_key);
  if (receipt.size() > kMaxValue || values.count(receipt_key)) throw StoreFailure(StoreError::kInvalid);
  const auto lease = backend_.Acquire();
  if (!lease) throw StoreFailure(StoreError::kNotOwner);
  Records records;
  Load(backend_, records);
  const auto existing = records.entries.find(receipt_key);
  if (existing != records.entries.end()) {
    if (existing->second != receipt) throw StoreFailure(StoreError::kCorrupt);
    return;
  }
  for (const auto& value : values) {
    ValidateKey(value.first);
    if (value.second.size() > kMaxValue) throw StoreFailure(StoreError::kLimit);
    auto found = records.entries.find(value.first);
    if (found != records.entries.end() && found->second != value.second) throw StoreFailure(StoreError::kCorrupt);
    records.entries.insert(value);
  }
  records.entries.emplace(receipt_key, receipt);
  Save(backend_, records);
}

void ProtectedStore::Change(const std::string& key, const std::string* value) {
  const auto lease = backend_.Acquire();
  if (!lease) throw StoreFailure(StoreError::kNotOwner);
  Records records;
  Load(backend_, records);  // Fail before writing if existing data is unreadable.
  const auto found = records.entries.find(key);
  if (!value && found == records.entries.end()) return;
  if (value && found != records.entries.end() && found->second == *value) return;
  if (found != records.entries.end()) {
    Wipe(found->second.data(), found->second.size());
    records.entries.erase(found);
  }
  if (value) records.entries.emplace(key, *value);
  Save(backend_, records);
}
}  // namespace desktop_services
