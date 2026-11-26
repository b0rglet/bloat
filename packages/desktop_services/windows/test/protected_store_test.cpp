#include "../protected_store.h"

#include <algorithm>
#include <cstdlib>
#include <functional>
#include <iostream>

using namespace desktop_services;
namespace {
void Check(bool value, const char* message) {
  if (!value) { std::cerr << message << '\n'; std::exit(1); }
}
void Fails(const std::function<void()>& operation, StoreError expected) {
  try { operation(); }
  catch (const StoreFailure& error) {
    Check(error.code() == expected, "wrong storage error classification");
    Check(std::string(error.what()).find("synthetic") == std::string::npos, "error disclosed input");
    return;
  }
  Check(false, "storage failure was accepted");
}

// In-memory test double only. This transform is NOT encryption and is never
// compiled into the native backend or used to persist application secrets.
struct Backend final : ProtectedStoreBackend {
  enum class Failure { kNone, kRead, kDecrypt, kEncrypt, kStage, kFlush, kPublish, kAfterPublish };
  Failure failure = Failure::kNone;
  bool primary = true, locked = false;
  int reads = 0, publications = 0;
  std::optional<StoreBytes> committed, staging;
  struct Lease final : StoreLease {
    bool& locked;
    explicit Lease(bool& flag) : locked(flag) { locked = true; }
    ~Lease() override { locked = false; }
  };
  std::unique_ptr<StoreLease> Acquire() override {
    if (!primary) throw StoreFailure(StoreError::kNotOwner);
    if (locked) throw StoreFailure(StoreError::kBusy);
    return std::make_unique<Lease>(locked);
  }
  std::optional<StoreBytes> Read() override {
    Check(locked, "read outside lease");
    ++reads;
    if (failure == Failure::kRead) throw StoreFailure(StoreError::kUnavailable);
    return committed;
  }
  static StoreBytes Seal(const StoreBytes& plain) {
    StoreBytes result{0xa5, 0x42};
    for (const auto byte : plain) result.push_back(byte ^ 0xa5);
    return result;
  }
  StoreBytes Protect(const StoreBytes& plain) override {
    Check(locked, "protection outside lease");
    if (failure == Failure::kEncrypt) throw StoreFailure(StoreError::kUnavailable);
    return Seal(plain);
  }
  StoreBytes Unprotect(const StoreBytes& bytes) override {
    Check(locked, "decryption outside lease");
    if (failure == Failure::kDecrypt) throw StoreFailure(StoreError::kUnavailable);
    if (bytes.size() < 2 || bytes[0] != 0xa5 || bytes[1] != 0x42) throw StoreFailure(StoreError::kCorrupt);
    StoreBytes result;
    for (std::size_t i = 2; i != bytes.size(); ++i) result.push_back(bytes[i] ^ 0xa5);
    return result;
  }
  void Publish(const StoreBytes& bytes) override {
    Check(locked, "publication outside lease");
    ++publications;
    staging = bytes;
    if (failure == Failure::kStage) {
      staging->resize(staging->size() / 2);
      throw StoreFailure(StoreError::kUnavailable);
    }
    if (failure == Failure::kFlush || failure == Failure::kPublish) throw StoreFailure(StoreError::kUnavailable);
    committed = staging;
    staging.reset();
    if (failure == Failure::kAfterPublish) throw StoreFailure(StoreError::kUnavailable);
  }
};
}  // namespace

int main() {
  {
    Backend backend;
    ProtectedStore first(backend), second(backend);
    Check(!first.Get("absent"), "missing key must stay absent");
    first.Put("account", "synthetic-session");
    second.Put("archive", "synthetic-archive");
    Check(first.Get("archive") == "synthetic-archive", "instances must reload committed records");
    second.Erase("account");
    Check(!first.Get("account") && first.Get("archive"), "erase must retain unrelated keys");
    const auto count = backend.publications;
    first.Erase("missing");
    first.Put("archive", "synthetic-archive");
    Check(backend.publications == count, "unchanged updates must not rewrite credentials");
    first.Erase("archive");
    Check(backend.committed && !second.Get("archive"), "erasing the last key commits an empty protected map");
    const std::string text(backend.committed->begin(), backend.committed->end());
    Check(text.find("synthetic") == std::string::npos, "backend received plaintext");
  }
  for (const auto point : {Backend::Failure::kRead, Backend::Failure::kDecrypt, Backend::Failure::kEncrypt,
                           Backend::Failure::kStage, Backend::Failure::kFlush, Backend::Failure::kPublish,
                           Backend::Failure::kAfterPublish}) {
    Backend backend;
    ProtectedStore store(backend);
    store.Put("account", "synthetic-old");
    const auto old = backend.committed;
    const auto count = backend.publications;
    backend.failure = point;
    Fails([&] { store.Put("account", "synthetic-new"); }, StoreError::kUnavailable);
    Check(!backend.locked, "failed transaction leaked the lease");
    Check(backend.publications <= count + 1, "write failure caused an unbounded retry");
    if (point != Backend::Failure::kAfterPublish) Check(backend.committed == old, "failed write damaged committed data");
    backend.failure = Backend::Failure::kNone;
    // A subsequent operation reloads either complete committed value and never
    // promotes an unfinished staging file or writes an old cached map back.
    store.Put("archive", "synthetic-key");
    Check(store.Get("account") == (point == Backend::Failure::kAfterPublish ? "synthetic-new" : "synthetic-old"),
          "retry lost or resurrected committed data");
  }
  for (const auto& malformed : std::vector<StoreBytes>{
         {}, {1, 2, 3}, Backend::Seal({1, 2, 3}),
         Backend::Seal({0x44, 0x53, 0x56, 0x31, 0xff, 0xff, 0xff, 0xff}),
         Backend::Seal({0x44, 0x53, 0x56, 0x31, 0, 0, 0, 0, 99})}) {
    Backend backend;
    backend.committed = malformed;
    ProtectedStore store(backend);
    Fails([&] { store.Get("account"); }, StoreError::kCorrupt);
    Fails([&] { store.Put("account", "synthetic-new"); }, StoreError::kCorrupt);
    Fails([&] { store.Erase("account"); }, StoreError::kCorrupt);
    Check(backend.committed == malformed && backend.publications == 0, "corrupt data was changed");
  }
  {
    Backend backend;
    ProtectedStore store(backend);
    store.Put("account", "synthetic-session");
    StoreBytes plain;
    {
      const auto lease = backend.Acquire();
      plain = backend.Unprotect(*backend.committed);
    }
    std::vector<StoreBytes> malformed;
    for (std::size_t length = 0; length < plain.size(); ++length) {
      malformed.emplace_back(plain.begin(), plain.begin() + length);
    }
    auto duplicate = plain;
    duplicate[4] = 2;
    duplicate.insert(duplicate.end(), plain.begin() + 8, plain.end());
    malformed.push_back(std::move(duplicate));
    auto nul_key = plain;
    nul_key[12] = 0;
    malformed.push_back(std::move(nul_key));
    for (const auto& bytes : malformed) {
      backend.committed = Backend::Seal(bytes);
      const auto committed = backend.committed;
      const auto publications = backend.publications;
      Fails([&] { store.Get("account"); }, StoreError::kCorrupt);
      Fails([&] { store.Erase("account"); }, StoreError::kCorrupt);
      Check(backend.committed == committed && backend.publications == publications && !backend.locked,
            "malformed protected records were mutated or retained a lease");
    }
  }
  {
    Backend backend;
    ProtectedStore store(backend);
    backend.primary = false;
    Fails([&] { store.Get("key"); }, StoreError::kNotOwner);
    Check(backend.reads == 0, "secondary instance opened credentials");
    backend.primary = true;
    const auto held = backend.Acquire();
    Fails([&] { store.Put("key", "synthetic"); }, StoreError::kBusy);
    Check(backend.reads == 0, "concurrent writer bypassed the lease");
  }
  {
    Backend backend;
    ProtectedStore store(backend);
    Fails([&] { store.Put("", "synthetic"); }, StoreError::kInvalid);
    Fails([&] { store.Get(std::string("k\0ey", 4)); }, StoreError::kInvalid);
    Fails([&] { store.Get(std::string(ProtectedStore::kMaxKey + 1, 'x')); }, StoreError::kInvalid);
    Fails([&] { store.Put("key", std::string(ProtectedStore::kMaxValue + 1, 'x')); }, StoreError::kLimit);
    Check(backend.reads == 0 && !backend.committed, "invalid requests touched storage");
    // Oversized plaintext from a protector is rejected without a write.
    backend.committed = Backend::Seal(StoreBytes(ProtectedStore::kMaxPlaintext + 1, 0));
    Fails([&] { store.Erase("account"); }, StoreError::kCorrupt);
    Check(backend.publications == 0, "oversized data was overwritten");
  }
  {
    Backend backend; ProtectedStore store(backend);
    const std::map<std::string, std::string> legacy{{"account", "synthetic-token"}, {"archive", "synthetic-key"}};
    backend.failure = Backend::Failure::kStage;
    Fails([&] { store.Import(legacy, "receipt", "hash"); }, StoreError::kUnavailable);
    Check(!backend.committed, "partial migration was published");
    backend.failure = Backend::Failure::kNone;
    store.Import(legacy, "receipt", "hash");
    Check(store.Get("account") == "synthetic-token" && store.Get("receipt") == "hash", "migration was not atomic");
    store.Erase("account");
    store.Import(legacy, "receipt", "hash");
    Check(!store.Get("account"), "cleanup retry resurrected a signed-out account");
    Fails([&] { store.Import(legacy, "receipt", "different"); }, StoreError::kCorrupt);
    Check(store.Get("archive") == "synthetic-key", "conflict destroyed an archive");
  }
  for (const auto failure : {Backend::Failure::kRead, Backend::Failure::kDecrypt,
       Backend::Failure::kEncrypt, Backend::Failure::kStage, Backend::Failure::kFlush,
       Backend::Failure::kPublish, Backend::Failure::kAfterPublish}) {
    Backend backend; ProtectedStore store(backend);
    store.Put("existing", "preserved");
    const auto previous = backend.committed;
    const std::map<std::string, std::string> legacy{{"account", "synthetic-token"}, {"archive", "synthetic-key"}};
    backend.failure = failure;
    Fails([&] { store.Import(legacy, "receipt", "hash"); }, StoreError::kUnavailable);
    Check(!backend.locked, "failed migration retained a transaction lease");
    backend.failure = Backend::Failure::kNone;
    const bool committed = failure == Backend::Failure::kAfterPublish;
    if (!committed) {
      Check(backend.committed == previous && !store.Get("receipt") && !store.Get("account"), "failed migration partially published values/receipt");
    } else {
      Check(store.Get("receipt") == "hash" && store.Get("account") == "synthetic-token", "uncertain commit separated migration from receipt");
      store.Erase("account");
    }
    store.Import(legacy, "receipt", "hash");
    Check(store.Get("existing") == "preserved" && store.Get("archive") == "synthetic-key", "migration retry damaged unrelated data");
    Check(committed ? !store.Get("account") : store.Get("account") == "synthetic-token", "migration retry resurrected a signed-out credential");
  }
  {
    Backend backend; ProtectedStore store(backend);
    store.Put("z-conflict", "keep");
    const auto previous = backend.committed;
    Fails([&] { store.Import({{"a-new", "new"}, {"z-conflict", "different"}}, "receipt", "hash"); }, StoreError::kCorrupt);
    Check(backend.committed == previous && !store.Get("a-new") && !store.Get("receipt"), "merge conflict partially imported credentials");
  }
  {
    // Several values in one transaction: one publication, none when nothing
    // changes, and no partial result on a refused or failed write.
    Backend backend; ProtectedStore store(backend);
    store.Put("account", "synthetic-session");
    auto count = backend.publications;
    store.PutAll({{"seen", "one"}, {"delivered", "card"}});
    Check(backend.publications == count + 1 && store.Get("seen") == "one" &&
              store.Get("delivered") == "card" && store.Get("account") == "synthetic-session",
          "combined values were not committed in one publication");
    count = backend.publications;
    store.PutAll({{"seen", "one"}, {"delivered", "card"}});
    store.PutAll({});
    Check(backend.publications == count, "unchanged combined values rewrote credentials");
    store.PutAll({{"seen", "two"}, {"delivered", "card"}});
    Check(backend.publications == count + 1 && store.Get("seen") == "two", "one changed value was not committed");
    const auto previous = backend.committed;
    Fails([&] { store.PutAll({{"seen", "three"}, {"", "x"}}); }, StoreError::kInvalid);
    Fails([&] { store.PutAll({{"seen", "three"}, {"delivered", std::string(ProtectedStore::kMaxValue + 1, 'x')}}); },
          StoreError::kLimit);
    Check(backend.committed == previous, "a refused combined write changed the store");
    for (const auto failure : {Backend::Failure::kRead, Backend::Failure::kDecrypt, Backend::Failure::kEncrypt,
                               Backend::Failure::kStage, Backend::Failure::kFlush, Backend::Failure::kPublish}) {
      backend.failure = failure;
      Fails([&] { store.PutAll({{"seen", "three"}, {"delivered", "other"}}); }, StoreError::kUnavailable);
      backend.failure = Backend::Failure::kNone;
      Check(!backend.locked && backend.committed == previous && store.Get("seen") == "two" &&
                store.Get("delivered") == "card",
            "a failed combined write published part of its values");
    }
  }
  std::cout << "Protected store: recovery, corruption, isolation, limits, migration, combined writes and lease failures passed.\n";
}
