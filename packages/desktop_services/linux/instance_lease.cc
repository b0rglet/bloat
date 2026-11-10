#include "instance_lease.h"

#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <stdexcept>

namespace desktop_services {
namespace {

class Descriptor {
 public:
  explicit Descriptor(int value) : value_(value) {}
  ~Descriptor() { if (value_ >= 0) close(value_); }
  int get() const { return value_; }
  int release() { const int value = value_; value_ = -1; return value; }
 private:
  int value_;
};

bool Private(const struct stat& value) {
  return value.st_uid == getuid() && (value.st_mode & 0077) == 0;
}

}  // namespace

InstanceLease::~InstanceLease() {
  if (descriptor_ >= 0) close(descriptor_);
}

bool InstanceLease::Acquire(const std::string& private_directory) {
  if (descriptor_ >= 0) return true;
  if (mkdir(private_directory.c_str(), 0700) != 0 && errno != EEXIST)
    throw std::runtime_error("Could not create the private application directory.");
  Descriptor directory(open(private_directory.c_str(),
                            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
  struct stat status {};
  if (directory.get() < 0 || fstat(directory.get(), &status) != 0 ||
      !S_ISDIR(status.st_mode) || !Private(status))
    throw std::runtime_error("The application directory is not private.");
  Descriptor lease(openat(directory.get(), "instance.lock",
                          O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600));
  if (lease.get() < 0 || fstat(lease.get(), &status) != 0 ||
      !S_ISREG(status.st_mode) || !Private(status) || status.st_nlink != 1)
    throw std::runtime_error("The application lease is not a private regular file.");
  if (flock(lease.get(), LOCK_EX | LOCK_NB) != 0) {
    if (errno == EWOULDBLOCK || errno == EAGAIN) return false;
    throw std::runtime_error("Could not acquire the application lease.");
  }
  descriptor_ = lease.release();
  return true;
}

}  // namespace desktop_services
