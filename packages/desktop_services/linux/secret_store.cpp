#include "secret_store.h"

#include <gio/gio.h>
#include <libsecret/secret.h>

#include <map>
#include <utility>
#include <vector>

#include "desktop_codec.h"

namespace desktop_services {
namespace {

[[noreturn]] void Unavailable() { throw StoreFailure(StoreError::kUnavailable); }

// Records are kept in one item per application. The name is the schema's
// identity in the Secret Service and must stay stable.
const SecretSchema kStoreSchema = {
    "dev.slopbot.desktop_services.Store",
    SECRET_SCHEMA_NONE,
    {{"application", SECRET_SCHEMA_ATTRIBUTE_STRING},
     {"format", SECRET_SCHEMA_ATTRIBUTE_STRING},
     {nullptr, SECRET_SCHEMA_ATTRIBUTE_STRING}},
    0, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr};

constexpr char kStoreFormat[] = "protected-store-v1";
constexpr char kLegacyReceipt[] =
    "desktop_services.legacy-flutter-secure-storage.v1";
constexpr char kOctets[] = "application/octet-stream";

struct ItemList {
  std::vector<SecretItem*> items;
  ItemList() = default;
  ItemList(const ItemList&) = delete;
  ItemList& operator=(const ItemList&) = delete;
  ~ItemList() {
    for (auto* item : items) g_object_unref(item);
  }
};

struct Bytes {
  StoreBytes bytes;
  ~Bytes() { Wipe(bytes.data(), bytes.size()); }
};

struct RecordsGuard {
  std::map<std::string, std::string>& records;
  ~RecordsGuard() {
    for (auto& entry : records) Wipe(entry.second.data(), entry.second.size());
  }
};

GHashTable* NewAttributes() {
  return g_hash_table_new(g_str_hash, g_str_equal);
}

class SecretServiceStore final : public LinuxRecordStore,
                                 private ProtectedStoreBackend {
 public:
  SecretServiceStore(std::string application_id, std::string application_name)
      : application_(std::move(application_id)),
        legacy_account_(application_ + ".secureStorage"),
        label_(application_name.empty() ? application_ : std::move(application_name)),
        cancellable_(g_cancellable_new()),
        store_(*this) {}

  ~SecretServiceStore() override {
    g_clear_object(&service_);
    g_object_unref(cancellable_);
  }

  std::optional<std::string> Get(const std::string& key) override {
    return Run([&] { return store_.Get(key); });
  }
  void Put(const std::string& key, const std::string& value) override {
    Run([&] { store_.Put(key, value); return 0; });
  }
  void Erase(const std::string& key) override {
    Run([&] { store_.Erase(key); return 0; });
  }
  void Cancel() override { g_cancellable_cancel(cancellable_); }

 private:
  template <typename Operation>
  auto Run(Operation operation) -> decltype(operation()) {
    try {
      if (!migrated_) {
        MigrateLegacy();
        migrated_ = true;
      }
      return operation();
    } catch (...) {
      // A failed call may leave a stale session; reopen for the next request.
      g_clear_object(&service_);
      throw;
    }
  }

  SecretService* Service() {
    if (g_cancellable_is_cancelled(cancellable_)) Unavailable();
    if (service_ == nullptr) {
      g_autoptr(GError) error = nullptr;
      // A private instance: this thread owns it, unlike the shared default.
      service_ = secret_service_open_sync(SECRET_TYPE_SERVICE, nullptr,
                                          SECRET_SERVICE_OPEN_SESSION,
                                          cancellable_, &error);
      if (service_ == nullptr) Unavailable();
    }
    return service_;
  }

  void Search(const SecretSchema* schema, GHashTable* attributes,
              bool load_secrets, ItemList& result, bool unlock = true) {
    auto flags = static_cast<SecretSearchFlags>(
        SECRET_SEARCH_ALL | (unlock ? SECRET_SEARCH_UNLOCK : SECRET_SEARCH_NONE) |
        (load_secrets ? SECRET_SEARCH_LOAD_SECRETS : SECRET_SEARCH_NONE));
    g_autoptr(GError) error = nullptr;
    GList* found = secret_service_search_sync(Service(), schema, attributes,
                                              flags, cancellable_, &error);
    if (error != nullptr) {
      g_list_free_full(found, g_object_unref);
      Unavailable();
    }
    for (GList* entry = found; entry != nullptr; entry = entry->next) {
      result.items.push_back(SECRET_ITEM(entry->data));
    }
    g_list_free(found);
    // An unlock the user declined leaves the item locked.
    for (auto* item : result.items) {
      if (secret_item_get_locked(item)) Unavailable();
    }
  }

  void SearchStore(bool load_secrets, ItemList& result) {
    g_autoptr(GHashTable) attributes = NewAttributes();
    g_hash_table_insert(attributes, const_cast<char*>("application"),
                        const_cast<char*>(application_.c_str()));
    g_hash_table_insert(attributes, const_cast<char*>("format"),
                        const_cast<char*>(kStoreFormat));
    Search(&kStoreSchema, attributes, load_secrets, result);
    if (result.items.size() > 1) throw StoreFailure(StoreError::kCorrupt);
  }

  static void Secret(SecretItem* item, Bytes& result) {
    SecretValue* value = secret_item_get_secret(item);
    if (value == nullptr) Unavailable();
    gsize length = 0;
    const gchar* data = secret_value_get(value, &length);
    result.bytes.assign(reinterpret_cast<const std::uint8_t*>(data),
                        reinterpret_cast<const std::uint8_t*>(data) + length);
    secret_value_unref(value);
  }

  // ProtectedStoreBackend. The storage thread serializes all requests and the
  // host's instance lease admits one process, so a lease has nothing to hold.
  std::unique_ptr<StoreLease> Acquire() override {
    return std::make_unique<StoreLease>();
  }
  std::optional<StoreBytes> Read() override {
    ItemList found;
    SearchStore(true, found);
    if (found.items.empty()) return std::nullopt;
    Bytes bytes;
    Secret(found.items.front(), bytes);
    return std::exchange(bytes.bytes, {});
  }
  // The Secret Service encrypts its items; records cross the bus inside the
  // session negotiated by SECRET_SERVICE_OPEN_SESSION.
  StoreBytes Protect(const StoreBytes& plaintext) override { return plaintext; }
  StoreBytes Unprotect(const StoreBytes& ciphertext) override { return ciphertext; }
  void Publish(const StoreBytes& bytes) override {
    ItemList found;
    SearchStore(false, found);
    SecretValue* value = secret_value_new(
        reinterpret_cast<const gchar*>(bytes.data()),
        static_cast<gssize>(bytes.size()), kOctets);
    g_autoptr(GError) error = nullptr;
    gboolean stored;
    if (!found.items.empty()) {
      // Replace the existing item wherever it lives, so a changed default
      // collection can never leave two competing copies.
      stored = secret_item_set_secret_sync(found.items.front(), value,
                                           cancellable_, &error);
    } else {
      g_autoptr(GHashTable) attributes = NewAttributes();
      g_hash_table_insert(attributes, const_cast<char*>("application"),
                          const_cast<char*>(application_.c_str()));
      g_hash_table_insert(attributes, const_cast<char*>("format"),
                          const_cast<char*>(kStoreFormat));
      stored = secret_service_store_sync(Service(), &kStoreSchema, attributes,
                                         SECRET_COLLECTION_DEFAULT,
                                         label_.c_str(), value, cancellable_,
                                         &error);
    }
    secret_value_unref(value);
    if (!stored || error != nullptr) Unavailable();
  }

  // flutter_secure_storage 3.x kept every record as one JSON object in an item
  // whose "account" attribute is "<application id>.secureStorage". Its schema
  // name was not stable, so the item is found by that attribute alone.
  void MigrateLegacy() {
    const auto receipt = store_.Get(kLegacyReceipt);
    g_autoptr(GHashTable) attributes = NewAttributes();
    g_hash_table_insert(attributes, const_cast<char*>("account"),
                        const_cast<char*>(legacy_account_.c_str()));
    if (receipt) {
      // The committed record set is authoritative. The receipt lists the
      // SHA-256 of every legacy item present at import, newest first, so an
      // interrupted cleanup is finished here. A different item comes from a
      // later legacy client: it is preserved, never reimported, and never
      // blocks the new store.
      if (*receipt == "absent") return;
      g_auto(GStrv) migrated = g_strsplit(receipt->c_str(), ",", -1);
      try {
        ItemList leftovers;
        Search(nullptr, attributes, true, leftovers, false);
        for (auto* item : leftovers.items) {
          Bytes secret;
          Secret(item, secret);
          g_autofree gchar* hash = g_compute_checksum_for_data(
              G_CHECKSUM_SHA256, secret.bytes.data(), secret.bytes.size());
          if (g_strv_contains(migrated, hash))
            secret_item_delete_sync(item, cancellable_, nullptr);
        }
      } catch (const StoreFailure&) {
        // Locked legacy records may be cleaned up on a later open.
      }
      return;
    }
    ItemList legacy;
    Search(nullptr, attributes, true, legacy);
    if (legacy.items.empty()) {
      store_.Import({}, kLegacyReceipt, "absent");
      return;
    }
    // Older builds could leave more than one item; the plugin rewrote its
    // current item on every change, so the newest one holds its records.
    std::vector<Bytes> secrets(legacy.items.size());
    std::size_t newest = 0;
    for (std::size_t i = 0; i != legacy.items.size(); ++i) {
      Secret(legacy.items[i], secrets[i]);
      if (secret_item_get_modified(legacy.items[i]) >
          secret_item_get_modified(legacy.items[newest])) newest = i;
    }
    for (std::size_t i = 0; i != legacy.items.size(); ++i) {
      if (i != newest && secrets[i].bytes != secrets[newest].bytes &&
          secret_item_get_modified(legacy.items[i]) ==
              secret_item_get_modified(legacy.items[newest])) {
        throw StoreFailure(StoreError::kCorrupt);
      }
    }
    const auto& source = secrets[newest].bytes;
    const auto digest = [](const Bytes& secret) {
      g_autofree gchar* hash = g_compute_checksum_for_data(
          G_CHECKSUM_SHA256, secret.bytes.data(), secret.bytes.size());
      return std::string(hash);
    };
    // The newest item's hash first, then each other distinct item's.
    std::string receipt_value = digest(secrets[newest]);
    for (const auto& secret : secrets) {
      const auto hash = digest(secret);
      if (receipt_value.find(hash) == std::string::npos) receipt_value += "," + hash;
    }
    std::map<std::string, std::string> records;
    RecordsGuard guard{records};
    if (!source.empty()) records = DecodeLegacyRecords(source);
    store_.Import(records, kLegacyReceipt, receipt_value);
    if (store_.Get(kLegacyReceipt) != receipt_value) Unavailable();

    // A failure or crash leaves items that the receipt names; the next open
    // removes them.
    for (auto* item : legacy.items) secret_item_delete_sync(item, cancellable_, nullptr);
  }

  const std::string application_, legacy_account_, label_;
  GCancellable* cancellable_;
  SecretService* service_ = nullptr;
  bool migrated_ = false;
  ProtectedStore store_;
};

}  // namespace

std::unique_ptr<LinuxRecordStore> NewSecretServiceStore(
    std::string application_id, std::string application_name) {
  return std::make_unique<SecretServiceStore>(std::move(application_id),
                                              std::move(application_name));
}

struct LinuxStorageWorker::Job {
  LinuxStoreOperation operation;
  std::string key, value;
  GMainContext* context;
  Reply reply;
  ~Job() {
    Wipe(value.data(), value.size());
    g_main_context_unref(context);
  }
};

namespace {
struct Delivery {
  LinuxStorageWorker::Reply reply;
  std::optional<StoreError> error;
  std::optional<std::string> value;
  ~Delivery() {
    if (value) Wipe(value->data(), value->size());
  }
};
}  // namespace

LinuxStorageWorker::LinuxStorageWorker(std::unique_ptr<LinuxRecordStore> store)
    : store_(std::move(store)), thread_([this] { Run(); }) {}

LinuxStorageWorker::~LinuxStorageWorker() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    closing_ = true;
    jobs_.clear();
  }
  store_->Cancel();
  ready_.notify_all();
  thread_.join();
}

void LinuxStorageWorker::Submit(LinuxStoreOperation operation, std::string key,
                                std::string value, Reply reply) {
  auto job = std::unique_ptr<Job>(new Job{operation, std::move(key),
                                          std::move(value),
                                          g_main_context_ref_thread_default(),
                                          std::move(reply)});
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (closing_) return;
    jobs_.push_back(std::move(job));
  }
  ready_.notify_one();
}

void LinuxStorageWorker::Run() {
  // Objects created here, including Secret Service proxies, belong to this
  // thread's context rather than the GTK main context.
  GMainContext* context = g_main_context_new();
  g_main_context_push_thread_default(context);
  for (;;) {
    std::unique_ptr<Job> job;
    {
      std::unique_lock<std::mutex> lock(mutex_);
      ready_.wait(lock, [this] { return closing_ || !jobs_.empty(); });
      if (closing_) break;
      job = std::move(jobs_.front());
      jobs_.pop_front();
    }
    auto delivery = std::make_unique<Delivery>();
    try {
      switch (job->operation) {
        case LinuxStoreOperation::kRead:
          delivery->value = store_->Get(job->key);
          break;
        case LinuxStoreOperation::kWrite:
          store_->Put(job->key, job->value);
          break;
        case LinuxStoreOperation::kDelete:
          store_->Erase(job->key);
          break;
      }
    } catch (const StoreFailure& failure) {
      delivery->error = failure.code();
    } catch (...) {
      delivery->error = StoreError::kUnavailable;
    }
    while (g_main_context_iteration(context, FALSE)) {
    }
    delivery->reply = std::move(job->reply);
    g_main_context_invoke_full(
        job->context, G_PRIORITY_DEFAULT,
        [](gpointer data) -> gboolean {
          auto* value = static_cast<Delivery*>(data);
          value->reply(value->error, value->value);
          return G_SOURCE_REMOVE;
        },
        delivery.release(),
        [](gpointer data) { delete static_cast<Delivery*>(data); });
  }
  g_main_context_pop_thread_default(context);
  g_main_context_unref(context);
}

}  // namespace desktop_services
