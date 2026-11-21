#ifndef DESKTOP_SERVICES_LINUX_SECRET_STORE_H_
#define DESKTOP_SERVICES_LINUX_SECRET_STORE_H_

#include <glib.h>

#include <condition_variable>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>

#include "protected_store.h"

namespace desktop_services {

// Opaque records for one application. Calls run on the storage thread.
class LinuxRecordStore {
 public:
  virtual ~LinuxRecordStore() = default;
  virtual std::optional<std::string> Get(const std::string& key) = 0;
  virtual void Put(const std::string& key, const std::string& value) = 0;
  virtual void Erase(const std::string& key) = 0;
  // Any thread: abandon a blocked request, including a pending unlock prompt.
  // The store may reject later requests.
  virtual void Cancel() = 0;
};

// The application's records in one Secret Service item, using the shared
// ProtectedStore format. The first request imports the records left by the
// flutter_secure_storage Linux plugin once and then removes that item. There is
// no plaintext fallback: an unavailable, locked or declined Secret Service
// fails the request.
std::unique_ptr<LinuxRecordStore> NewSecretServiceStore(
    std::string application_id, std::string application_name);

enum class LinuxStoreOperation { kRead, kWrite, kDelete };

// Runs every request on one worker thread, so the GTK main loop never waits for
// the Secret Service or for the user to answer a keyring prompt. Each reply runs
// on the GMainContext that was thread-default when its request was submitted,
// in submission order. Requests still queued at destruction get no reply.
class LinuxStorageWorker {
 public:
  using Reply = std::function<void(std::optional<StoreError> error,
                                   const std::optional<std::string>& value)>;

  explicit LinuxStorageWorker(std::unique_ptr<LinuxRecordStore> store);
  ~LinuxStorageWorker();
  LinuxStorageWorker(const LinuxStorageWorker&) = delete;
  LinuxStorageWorker& operator=(const LinuxStorageWorker&) = delete;

  void Submit(LinuxStoreOperation operation, std::string key, std::string value,
              Reply reply);

 private:
  struct Job;
  void Run();

  std::unique_ptr<LinuxRecordStore> store_;
  std::mutex mutex_;
  std::condition_variable ready_;
  std::deque<std::unique_ptr<Job>> jobs_;
  bool closing_ = false;
  std::thread thread_;
};

}  // namespace desktop_services

#endif  // DESKTOP_SERVICES_LINUX_SECRET_STORE_H_
