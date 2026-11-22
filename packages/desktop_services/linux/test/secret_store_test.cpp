// Linux secure storage: the storage thread and the Secret Service record store.
// Secret Service cases run a disposable gnome-keyring on a private test bus
// with no service activation, so they can never reach the user's keyring.
#include <gio/gio.h>
#include <glib/gstdio.h>
#include <libsecret/secret.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include "../secret_store.h"

using namespace desktop_services;

#define CHECK(condition)                                                     \
  do {                                                                       \
    if (!(condition)) {                                                      \
      std::fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, \
                   #condition);                                              \
      std::abort();                                                          \
    }                                                                        \
  } while (0)

namespace {

constexpr char kReceipt[] = "desktop_services.legacy-flutter-secure-storage.v1";

using Clock = std::chrono::steady_clock;

void Drain() {
  while (g_main_context_iteration(nullptr, FALSE)) {
  }
}

template <typename Condition>
bool PumpUntil(Condition condition, std::chrono::milliseconds limit) {
  const auto deadline = Clock::now() + limit;
  while (!condition() && Clock::now() < deadline) {
    Drain();
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
  return condition();
}

std::optional<StoreError> Failure(const std::function<void()>& operation) {
  try {
    operation();
  } catch (const StoreFailure& failure) {
    return failure.code();
  }
  return std::nullopt;
}

// A record store whose calls can be held on the storage thread.
class FakeStore final : public LinuxRecordStore {
 public:
  std::optional<std::string> Get(const std::string& key) override {
    Enter();
    const auto found = records_.find(key);
    return found == records_.end() ? std::nullopt
                                   : std::optional<std::string>(found->second);
  }
  void Put(const std::string& key, const std::string& value) override {
    Enter();
    if (value.size() > 8) throw StoreFailure(StoreError::kLimit);
    records_[key] = value;
  }
  void Erase(const std::string& key) override {
    Enter();
    records_.erase(key);
  }
  void Cancel() override {
    std::lock_guard<std::mutex> lock(mutex_);
    cancelled_ = true;
    changed_.notify_all();
  }
  void Hold(bool hold) {
    std::lock_guard<std::mutex> lock(mutex_);
    held_ = hold;
    changed_.notify_all();
  }
  bool Waiting() {
    std::lock_guard<std::mutex> lock(mutex_);
    return waiting_;
  }
  std::thread::id caller() {
    std::lock_guard<std::mutex> lock(mutex_);
    return caller_;
  }

 private:
  void Enter() {
    std::unique_lock<std::mutex> lock(mutex_);
    caller_ = std::this_thread::get_id();
    waiting_ = held_;
    changed_.wait(lock, [this] { return !held_ || cancelled_; });
    waiting_ = false;
    if (cancelled_) throw StoreFailure(StoreError::kUnavailable);
  }
  std::mutex mutex_;
  std::condition_variable changed_;
  bool held_ = false, cancelled_ = false, waiting_ = false;
  std::thread::id caller_;
  std::map<std::string, std::string> records_;
};

struct Replies {
  std::vector<std::string> entries;
  std::vector<std::thread::id> threads;
  LinuxStorageWorker::Reply Add() {
    return [this](std::optional<StoreError> error,
                  const std::optional<std::string>& value) {
      threads.push_back(std::this_thread::get_id());
      entries.push_back(error ? "error:" + std::to_string(static_cast<int>(*error))
                        : value ? "value:" + *value
                                : "none");
    };
  }
};

void TestWorkerOrderAndContext() {
  auto* store = new FakeStore;
  LinuxStorageWorker worker{std::unique_ptr<LinuxRecordStore>(store)};
  Replies replies;
  worker.Submit(LinuxStoreOperation::kWrite, "a", "1", replies.Add());
  worker.Submit(LinuxStoreOperation::kRead, "a", "", replies.Add());
  worker.Submit(LinuxStoreOperation::kDelete, "a", "", replies.Add());
  worker.Submit(LinuxStoreOperation::kRead, "a", "", replies.Add());
  worker.Submit(LinuxStoreOperation::kWrite, "b", "too long value", replies.Add());
  CHECK(PumpUntil([&] { return replies.entries.size() == 5; },
                  std::chrono::seconds(5)));
  const std::vector<std::string> expected = {
      "none", "value:1", "none", "none",
      "error:" + std::to_string(static_cast<int>(StoreError::kLimit))};
  CHECK(replies.entries == expected);
  for (const auto id : replies.threads) CHECK(id == std::this_thread::get_id());
  CHECK(store->caller() != std::this_thread::get_id());
}

void TestBlockedStoreKeepsMainLoopRunning() {
  auto* store = new FakeStore;
  LinuxStorageWorker worker{std::unique_ptr<LinuxRecordStore>(store)};
  Replies replies;
  store->Hold(true);
  worker.Submit(LinuxStoreOperation::kRead, "a", "", replies.Add());
  CHECK(PumpUntil([&] { return store->Waiting(); }, std::chrono::seconds(5)));
  int ticks = 0;
  const auto source = g_timeout_add(5, [](gpointer data) -> gboolean {
    ++*static_cast<int*>(data);
    return G_SOURCE_CONTINUE;
  }, &ticks);
  CHECK(PumpUntil([&] { return ticks >= 20; }, std::chrono::seconds(5)));
  CHECK(replies.entries.empty());
  g_source_remove(source);
  store->Hold(false);
  CHECK(PumpUntil([&] { return replies.entries.size() == 1; },
                  std::chrono::seconds(5)));
  CHECK(replies.entries.front() == "none");
}

void TestDestructionCancelsBlockedRequest() {
  auto* store = new FakeStore;
  Replies replies;
  auto worker = std::make_unique<LinuxStorageWorker>(
      std::unique_ptr<LinuxRecordStore>(store));
  store->Hold(true);
  worker->Submit(LinuxStoreOperation::kRead, "blocked", "", replies.Add());
  worker->Submit(LinuxStoreOperation::kWrite, "queued", "x", replies.Add());
  CHECK(PumpUntil([&] { return store->Waiting(); }, std::chrono::seconds(5)));
  const auto started = Clock::now();
  worker.reset();
  CHECK(Clock::now() - started < std::chrono::seconds(2));
  Drain();
  // The cancelled request may still report its failure; the queued one never runs.
  CHECK(replies.entries.size() <= 1);
  if (!replies.entries.empty()) {
    CHECK(replies.entries.front() ==
          "error:" + std::to_string(static_cast<int>(StoreError::kUnavailable)));
  }
}

// A disposable gnome-keyring on a private bus.
class TestKeyring {
 public:
  TestKeyring() {
    bus_ = g_test_dbus_new(G_TEST_DBUS_NONE);
    g_test_dbus_up(bus_);
    g_autoptr(GError) error = nullptr;
    gchar* root = g_dir_make_tmp("bloat-secret-store-XXXXXX", &error);
    CHECK(root != nullptr);
    root_ = root;
    g_free(root);
    const auto data = root_ + "/data", runtime = root_ + "/runtime";
    CHECK(g_mkdir(data.c_str(), 0700) == 0 && g_mkdir(runtime.c_str(), 0700) == 0);
    gchar** environment = g_get_environ();
    environment = g_environ_setenv(environment, "DBUS_SESSION_BUS_ADDRESS",
                                   g_test_dbus_get_bus_address(bus_), TRUE);
    environment = g_environ_setenv(environment, "XDG_DATA_HOME", data.c_str(), TRUE);
    environment = g_environ_setenv(environment, "XDG_RUNTIME_DIR", runtime.c_str(), TRUE);
    environment = g_environ_unsetenv(environment, "GNOME_KEYRING_CONTROL");
    const gchar* argv[] = {"gnome-keyring-daemon", "--foreground", "--unlock",
                           "--components=secrets", nullptr};
    gint input = -1;
    if (!g_spawn_async_with_pipes(
            nullptr, const_cast<gchar**>(argv), environment,
            static_cast<GSpawnFlags>(G_SPAWN_SEARCH_PATH | G_SPAWN_DO_NOT_REAP_CHILD |
                                     G_SPAWN_STDOUT_TO_DEV_NULL | G_SPAWN_STDERR_TO_DEV_NULL),
            nullptr, nullptr, &daemon_, &input, nullptr, nullptr, &error)) {
      std::fputs("gnome-keyring-daemon is required for Secret Service tests.\n", stderr);
      std::exit(1);
    }
    g_strfreev(environment);
    const char password[] = "disposable-test-keyring";
    CHECK(write(input, password, sizeof(password) - 1) ==
          static_cast<ssize_t>(sizeof(password) - 1));
    close(input);
    g_autoptr(GDBusConnection) connection =
        g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &error);
    CHECK(connection != nullptr);
    const auto deadline = Clock::now() + std::chrono::seconds(15);
    bool ready = false;
    while (!ready && Clock::now() < deadline) {
      g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
          connection, "org.freedesktop.DBus", "/org/freedesktop/DBus",
          "org.freedesktop.DBus", "NameHasOwner",
          g_variant_new("(s)", "org.freedesktop.secrets"), G_VARIANT_TYPE("(b)"),
          G_DBUS_CALL_FLAGS_NONE, 1000, nullptr, nullptr);
      gboolean owned = FALSE;
      if (reply != nullptr) g_variant_get(reply, "(b)", &owned);
      ready = owned && g_file_test((data + "/keyrings/login.keyring").c_str(),
                                   G_FILE_TEST_EXISTS);
      if (!ready) std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    CHECK(ready);
  }
  ~TestKeyring() {
    secret_service_disconnect();
    kill(daemon_, SIGTERM);
    int status = 0;
    waitpid(daemon_, &status, 0);
    g_spawn_close_pid(daemon_);
    g_test_dbus_stop(bus_);
    g_object_unref(bus_);
    g_autoptr(GFile) root = g_file_new_for_path(root_.c_str());
    Remove(root);
  }

  SecretService* Service() {
    g_autoptr(GError) error = nullptr;
    auto* service = secret_service_get_sync(SECRET_SERVICE_OPEN_SESSION, nullptr, &error);
    CHECK(service != nullptr);
    return service;
  }

  std::vector<SecretItem*> Find(const char* attribute, const std::string& value,
                                bool load_secrets) {
    g_autoptr(SecretService) service = Service();
    g_autoptr(GHashTable) attributes = g_hash_table_new(g_str_hash, g_str_equal);
    g_hash_table_insert(attributes, const_cast<char*>(attribute),
                        const_cast<char*>(value.c_str()));
    g_autoptr(GError) error = nullptr;
    GList* found = secret_service_search_sync(
        service, nullptr, attributes,
        static_cast<SecretSearchFlags>(SECRET_SEARCH_ALL | SECRET_SEARCH_UNLOCK |
            (load_secrets ? SECRET_SEARCH_LOAD_SECRETS : SECRET_SEARCH_NONE)),
        nullptr, &error);
    CHECK(error == nullptr);
    std::vector<SecretItem*> items;
    for (GList* entry = found; entry != nullptr; entry = entry->next)
      items.push_back(SECRET_ITEM(entry->data));
    g_list_free(found);
    return items;
  }

  std::size_t Count(const char* attribute, const std::string& value) {
    auto items = Find(attribute, value, false);
    for (auto* item : items) g_object_unref(item);
    return items.size();
  }

  // The flutter_secure_storage 3.x item, including its unstable schema name.
  void StoreLegacy(const std::string& application, const std::string& json,
                   const char* collection = nullptr) {
    static const SecretSchema schema = {
        "&", SECRET_SCHEMA_NONE,
        {{"account", SECRET_SCHEMA_ATTRIBUTE_STRING},
         {nullptr, SECRET_SCHEMA_ATTRIBUTE_STRING}},
        0, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr};
    g_autoptr(GError) error = nullptr;
    const auto label = application + "/FlutterSecureStorage";
    const auto account = application + ".secureStorage";
    CHECK(secret_password_store_sync(&schema, collection, label.c_str(), json.c_str(),
                                     nullptr, &error, "account", account.c_str(),
                                     nullptr));
    CHECK(error == nullptr);
  }

  void SetLocked(bool locked) {
    g_autoptr(SecretService) service = Service();
    g_autoptr(GError) error = nullptr;
    g_autoptr(SecretCollection) collection = secret_collection_for_alias_sync(
        service, SECRET_COLLECTION_DEFAULT, SECRET_COLLECTION_NONE, nullptr, &error);
    CHECK(collection != nullptr);
    GList* objects = g_list_append(nullptr, collection);
    if (locked) {
      CHECK(secret_service_lock_sync(service, objects, nullptr, nullptr, &error) == 1);
    }
    g_list_free(objects);
    CHECK(secret_collection_get_locked(collection) == locked);
  }

 private:
  static void Remove(GFile* file) {
    g_autoptr(GFileEnumerator) children = g_file_enumerate_children(
        file, G_FILE_ATTRIBUTE_STANDARD_NAME, G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS,
        nullptr, nullptr);
    if (children != nullptr) {
      GFile* child = nullptr;
      while (g_file_enumerator_iterate(children, nullptr, &child, nullptr, nullptr) &&
             child != nullptr) {
        Remove(child);
      }
    }
    g_file_delete(file, nullptr, nullptr);
  }

  GTestDBus* bus_ = nullptr;
  GPid daemon_ = 0;
  std::string root_;
};

std::string Sha256(const std::string& text) {
  g_autofree gchar* hash = g_compute_checksum_for_string(G_CHECKSUM_SHA256, text.c_str(),
                                                         static_cast<gssize>(text.size()));
  return hash;
}

void TestRecords(TestKeyring& keyring) {
  const std::string application = "dev.slopbot.desktop-services-test";
  auto store = NewSecretServiceStore(application, "Desktop services test");
  CHECK(!store->Get("missing"));
  CHECK(store->Get(kReceipt) == std::optional<std::string>("absent"));
  store->Put("a", "1");
  CHECK(store->Get("a") == std::optional<std::string>("1"));
  store->Put("a", "2");
  CHECK(store->Get("a") == std::optional<std::string>("2"));
  const std::string text = "\xe2\x9c\x93 \"quoted\" \\ line\nbreak";
  store->Put("text", text);
  const std::string large(ProtectedStore::kMaxValue, 'v');
  store->Put("large", large);
  CHECK(Failure([&] { store->Put("over", large + "v"); }) == StoreError::kLimit);
  store->Put("empty", "");
  CHECK(store->Get("empty") == std::optional<std::string>(""));
  store->Erase("a");
  store->Erase("a");
  CHECK(!store->Get("a"));

  // A new process sees the committed records; another application does not.
  auto reopened = NewSecretServiceStore(application, "Desktop services test");
  CHECK(reopened->Get("text") == std::optional<std::string>(text));
  CHECK(reopened->Get("large") == std::optional<std::string>(large));
  auto other = NewSecretServiceStore("dev.slopbot.other-test", "Other");
  CHECK(!other->Get("text"));

  // All records share one item labelled for the application.
  auto items = keyring.Find("application", application, false);
  CHECK(items.size() == 1);
  CHECK(std::string(secret_item_get_label(items.front())) == "Desktop services test");
  for (auto* item : items) g_object_unref(item);
}

void TestLegacyImport(TestKeyring& keyring) {
  const std::string application = "dev.slopbot.legacy-test";
  const std::string account = application + ".secureStorage";
  const std::string json =
      R"({"bloat.account.v1":"{\"storeId\":\"0123\"}","other":"✓ ok"})";
  keyring.StoreLegacy(application, json);
  CHECK(keyring.Count("account", account) == 1);
  {
    auto store = NewSecretServiceStore(application, "Legacy test");
    CHECK(store->Get("other") == std::optional<std::string>("\xe2\x9c\x93 ok"));
    CHECK(store->Get("bloat.account.v1") ==
          std::optional<std::string>(R"({"storeId":"0123"})"));
    CHECK(store->Get(kReceipt) == std::optional<std::string>(Sha256(json)));
    CHECK(keyring.Count("account", account) == 0);
    store->Erase("other");
  }
  // The receipt prevents importing deleted records again, and lets an
  // identical leftover item (an interrupted cleanup) be removed.
  keyring.StoreLegacy(application, json);
  {
    auto store = NewSecretServiceStore(application, "Legacy test");
    CHECK(!store->Get("other"));
    CHECK(keyring.Count("account", account) == 0);
  }
  // An interrupted older build can leave a different duplicate behind.
  // The committed store remains usable; the unrecognized item is preserved.
  keyring.StoreLegacy(application, R"({"other":"changed"})");
  {
    auto store = NewSecretServiceStore(application, "Legacy test");
    CHECK(!store->Get("other"));
    CHECK(store->Get("bloat.account.v1") == std::optional<std::string>(R"({"storeId":"0123"})"));
    store->Put("still-usable", "yes");
    CHECK(store->Get("still-usable") == std::optional<std::string>("yes"));
    CHECK(keyring.Count("account", account) == 1);
  }
}

void TestLegacyDuplicates(TestKeyring& keyring) {
  // Older builds could leave the plugin's item in two collections. The newest
  // is imported; the receipt names both, so a cleanup interrupted before the
  // older copy was deleted completes on a later open.
  const std::string application = "dev.slopbot.duplicate-legacy-test";
  const std::string account = application + ".secureStorage";
  const std::string older = R"({"bloat.account.v1":"old"})";
  const std::string newer = R"({"bloat.account.v1":"new"})";
  keyring.StoreLegacy(application, older, SECRET_COLLECTION_SESSION);
  // Secret Service modification times have one-second resolution.
  std::this_thread::sleep_for(std::chrono::milliseconds(1100));
  keyring.StoreLegacy(application, newer);
  CHECK(keyring.Count("account", account) == 2);
  {
    auto store = NewSecretServiceStore(application, "Duplicate legacy test");
    CHECK(store->Get("bloat.account.v1") == std::optional<std::string>("new"));
    CHECK(store->Get(kReceipt) == std::optional<std::string>(Sha256(newer) + "," + Sha256(older)));
    CHECK(keyring.Count("account", account) == 0);
  }
  // The state an interrupted cleanup leaves: the older copy is still there.
  keyring.StoreLegacy(application, older, SECRET_COLLECTION_SESSION);
  CHECK(keyring.Count("account", account) == 1);
  {
    auto store = NewSecretServiceStore(application, "Duplicate legacy test");
    CHECK(store->Get("bloat.account.v1") == std::optional<std::string>("new"));
    CHECK(keyring.Count("account", account) == 0);
  }
  // A later legacy client's item is not one the receipt names; it stays.
  keyring.StoreLegacy(application, R"({"bloat.account.v1":"later"})");
  {
    auto store = NewSecretServiceStore(application, "Duplicate legacy test");
    CHECK(store->Get("bloat.account.v1") == std::optional<std::string>("new"));
    CHECK(keyring.Count("account", account) == 1);
  }
}

void TestLegacyEdgeCases(TestKeyring& keyring) {
  // flutter_secure_storage treated an empty secret as an empty object.
  const std::string empty = "dev.slopbot.empty-legacy-test";
  keyring.StoreLegacy(empty, "");
  {
    auto store = NewSecretServiceStore(empty, "Empty legacy test");
    CHECK(!store->Get("anything"));
    CHECK(store->Get(kReceipt) == std::optional<std::string>(Sha256("")));
    CHECK(keyring.Count("account", empty + ".secureStorage") == 0);
  }
  // Undecodable records are preserved and nothing is imported.
  const std::string corrupt = "dev.slopbot.corrupt-legacy-test";
  keyring.StoreLegacy(corrupt, "{not json");
  {
    auto store = NewSecretServiceStore(corrupt, "Corrupt legacy test");
    CHECK(Failure([&] { store->Get("anything"); }) == StoreError::kCorrupt);
    CHECK(Failure([&] { store->Put("anything", "x"); }) == StoreError::kCorrupt);
  }
  CHECK(keyring.Count("account", corrupt + ".secureStorage") == 1);
  CHECK(keyring.Count("application", corrupt) == 0);
}

void TestLockedKeyring(TestKeyring& keyring) {
  const std::string application = "dev.slopbot.locked-test";
  NewSecretServiceStore(application, "Locked test")->Put("record", "kept");
  keyring.SetLocked(true);
  // This private bus has no prompter, so the unlock cannot be answered. The
  // main loop must keep running while the storage thread waits for it, and the
  // request must end either by declining the unlock or by cancellation.
  Replies replies;
  auto worker = std::make_unique<LinuxStorageWorker>(
      NewSecretServiceStore(application, "Locked test"));
  worker->Submit(LinuxStoreOperation::kRead, "record", "", replies.Add());
  int ticks = 0;
  const auto source = g_timeout_add(5, [](gpointer data) -> gboolean {
    ++*static_cast<int*>(data);
    return G_SOURCE_CONTINUE;
  }, &ticks);
  const bool answered =
      PumpUntil([&] { return !replies.entries.empty(); }, std::chrono::seconds(3));
  g_source_remove(source);
  // Unanswered, the prompt keeps the request open while the main loop runs.
  CHECK(answered || ticks >= 20);
  std::printf("  unlock %s after %d main-loop ticks\n",
              answered ? "declined" : "still pending", ticks);
  const auto started = Clock::now();
  worker.reset();
  CHECK(Clock::now() - started < std::chrono::seconds(5));
  Drain();
  CHECK(replies.entries.size() <= 1);
  if (!replies.entries.empty()) {
    CHECK(replies.entries.front() ==
          "error:" + std::to_string(static_cast<int>(StoreError::kUnavailable)));
  }
}

}  // namespace

int main(int argc, char** argv) {
  setvbuf(stdout, nullptr, _IONBF, 0);
  std::puts("Storage thread ordering and reply context");
  TestWorkerOrderAndContext();
  std::puts("Storage thread keeps the main loop running");
  TestBlockedStoreKeepsMainLoopRunning();
  std::puts("Storage thread cancellation");
  TestDestructionCancelsBlockedRequest();
  if (argc == 2 && std::string(argv[1]) == "--worker-only") return 0;
  TestKeyring keyring;
  std::puts("Secret Service records");
  TestRecords(keyring);
  std::puts("Secret Service legacy import");
  TestLegacyImport(keyring);
  std::puts("Secret Service legacy duplicates");
  TestLegacyDuplicates(keyring);
  std::puts("Secret Service legacy edge cases");
  TestLegacyEdgeCases(keyring);
  std::puts("Secret Service locked keyring");
  TestLockedKeyring(keyring);
  std::puts("Linux secure storage tests passed");
}
