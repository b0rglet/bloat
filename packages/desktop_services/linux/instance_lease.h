#ifndef DESKTOP_SERVICES_LINUX_INSTANCE_LEASE_H_
#define DESKTOP_SERVICES_LINUX_INSTANCE_LEASE_H_

#include <string>

namespace desktop_services {

// A process-lifetime lease, independent of a desktop session bus. The caller
// chooses its private app directory and must keep this object alive while any
// state owned by the application is open. The lease file is never unlinked:
// replacing its inode would allow a second owner to acquire a different lock.
class InstanceLease {
 public:
  InstanceLease() = default;
  ~InstanceLease();
  InstanceLease(const InstanceLease&) = delete;
  InstanceLease& operator=(const InstanceLease&) = delete;

  // Returns false if another process owns the lease. Unsafe paths and I/O
  // errors throw; callers must not start their account stores in either case.
  bool Acquire(const std::string& private_directory);

 private:
  int descriptor_ = -1;
};

}  // namespace desktop_services

#endif  // DESKTOP_SERVICES_LINUX_INSTANCE_LEASE_H_
