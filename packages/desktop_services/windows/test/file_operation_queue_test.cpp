#include "file_operation_queue.h"
#include "windows_files.h"

#include <cstdlib>
#include <iostream>

namespace {
using namespace desktop_services;
using Operation = std::function<void()>;
using Completion = std::function<void(FileResult)>;
using Queue = FileOperationQueue<Operation, Completion>;

void Check(bool value, const char* message) {
  if (!value) {
    std::cerr << message << '\n';
    std::exit(1);
  }
}
void Run(Queue& queue) {
  while (auto next = queue.Next()) {
    next->operation();
    if (next->completion) next->completion(FileResult{});
  }
}
void Cancel(std::vector<Completion> completions) {
  FileResult result;
  result.cancelled = true;
  for (const auto& complete : completions)
    if (complete) complete(result);
}
void ConcurrentTransfersKeepOrder() {
  Queue queue;
  std::vector<std::string> ran, completed;
  for (const auto& name : {"write first", "dialog", "read", "write last",
                           "commit", "close read", "cancel save"}) {
    const bool cleanup = std::string(name) == "close read" ||
                         std::string(name) == "cancel save";
    Check(queue.Push([&, name] { ran.emplace_back(name); },
                     [&, name](FileResult result) {
                       Check(result.status() == FileResult::Status::kSucceeded,
                             "completed work was not successful");
                       completed.emplace_back(name);
                     }, cleanup), "concurrent file work was rejected");
  }
  Run(queue);
  const std::vector<std::string> expected{
      "write first", "dialog", "read", "write last", "commit",
      "close read", "cancel save"};
  Check(ran == expected && completed == expected,
        "a dialog or cleanup reordered concurrent transfer operations");
}
void SuspensionCancelsCommitButKeepsCleanup() {
  Queue queue;
  bool read_open = true, stage_exists = true, published = false;
  int successful_commits = 0, cancelled_commits = 0, released_producers = 0;
  auto producer = std::shared_ptr<int>(new int(0), [&](int* value) {
    ++released_producers;
    delete value;
  });
  Check(queue.Push([producer] {}, nullptr, false), "dialog enqueue failed");
  producer.reset();
  Check(queue.Push([&] { published = true; }, [&](FileResult result) {
    if (result.status() == FileResult::Status::kSucceeded) ++successful_commits;
    if (result.status() == FileResult::Status::kCancelled) ++cancelled_commits;
  }, false), "commit enqueue failed");
  Check(queue.Push([&] { read_open = false; }, nullptr, true),
        "close read enqueue failed");
  Cancel(queue.Suspend(true));
  Check(!queue.Push([] {}, nullptr, false), "suspended dialog was admitted");
  Check(queue.Push([&] { stage_exists = false; }, nullptr, true),
        "suspension rejected cleanup of a cancelled save");
  Run(queue);
  Check(!read_open && !stage_exists && !published && successful_commits == 0 &&
            cancelled_commits == 1 && released_producers == 1,
        "suspension leaked a resource or reported a cancelled commit as saved");
  Cancel(queue.Suspend(false));
  Check(queue.Push([] {}, nullptr, false), "resume did not admit new work");
  Run(queue);
}
void ClosingReleasesQueuedOwners() {
  Queue queue;
  int released = 0, cancelled = 0;
  for (const bool cleanup : {false, true}) {
    auto owner = std::shared_ptr<int>(new int(0), [&](int* value) {
      ++released;
      delete value;
    });
    Check(queue.Push([owner] {}, [&](FileResult result) {
      Check(result.status() == FileResult::Status::kCancelled,
            "engine disposal reported unfinished work as successful");
      ++cancelled;
    }, cleanup), "enqueue before disposal failed");
  }
  Cancel(queue.Close());
  Check(released == 2 && cancelled == 2 && !queue.Next(),
        "engine disposal retained a queued source or completion");
  Check(!queue.Push([] {}, nullptr, false) &&
            !queue.Push([] {}, nullptr, true),
        "closed queue admitted more work");
}
}  // namespace
int main() {
  ConcurrentTransfersKeepOrder();
  SuspensionCancelsCommitButKeepsCleanup();
  ClosingReleasesQueuedOwners();
  std::cout << "File operations: FIFO, suspension cleanup and cancellation passed.\n";
}
