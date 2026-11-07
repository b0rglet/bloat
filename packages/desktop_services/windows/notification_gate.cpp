#include "notification_gate.h"

#include <algorithm>

namespace desktop_services {
namespace {
template <typename T>
bool Contains(const std::deque<T>& values, const T& value) {
  return std::find(values.begin(), values.end(), value) != values.end();
}

template <typename T>
void Append(std::deque<T>& values, T value, std::size_t limit) {
  values.push_back(std::move(value));
  while (values.size() > limit) values.pop_front();
}
}  // namespace

bool NotificationAction::operator==(const NotificationAction& other) const {
  return scope == other.scope && target == other.target && marker == other.marker;
}

NotificationGate::NotificationGate(std::vector<SeenMarker> seen) {
  for (auto& marker : seen) Append(seen_, std::move(marker), kSeenLimit);
}

std::uint64_t NotificationGate::Configure(bool enabled) {
  if (disposed_) return configuration_;
  configuration_ = ++epoch_;
  enabled_ = enabled;
  latest_.clear();
  return configuration_;
}

void NotificationGate::Bind(std::optional<std::string> scope) {
  if (disposed_) return;
  ++epoch_;
  bound_ = true;
  scope_ = std::move(scope);
  latest_.clear();
  viewed_.clear();
  suppressed_.clear();
  actions_.erase(std::remove_if(actions_.begin(), actions_.end(),
                               [this](const NotificationAction& action) {
                                 return !scope_ || action.scope != *scope_;
                               }),
                 actions_.end());
}

void NotificationGate::UpdateView(std::set<std::string> targets, bool focused) {
  if (disposed_) return;
  suppressed_ = std::move(targets);
  UpdateFocus(focused);
}

void NotificationGate::UpdateFocus(bool focused) {
  if (!focused || disposed_) return;
  for (auto item = latest_.begin(); item != latest_.end();) {
    if (suppressed_.count(item->second.visibility_target) != 0) {
      item = latest_.erase(item);
    } else {
      ++item;
    }
  }
}

bool NotificationGate::Permitted(const NotificationPost& post, bool focused) const {
  return !disposed_ && enabled_ && scope_ && post.scope == *scope_ &&
         !Contains(viewed_, SeenMarker{post.scope, post.marker}) &&
         !(focused && suppressed_.count(post.visibility_target) != 0);
}

std::optional<NotificationTicket> NotificationGate::Begin(
    NotificationPost post, std::uint64_t configuration, bool focused) {
  if (disposed_ || configuration != configuration_ || !enabled_ || !scope_ ||
      post.scope != *scope_ || post.identifier.empty() || post.target.empty() ||
      post.marker.empty()) return std::nullopt;
  if (post.visibility_target.empty()) post.visibility_target = post.target;
  UpdateFocus(focused);
  const SeenMarker marker{post.scope, post.marker};
  if (Contains(seen_, marker) || Contains(viewed_, marker)) return std::nullopt;
  // Backpressure must not mark an unadmitted request as seen.
  if (latest_.count(post.identifier) == 0 && latest_.size() == kPendingLimit) {
    return std::nullopt;
  }
  Append(seen_, marker, kSeenLimit);
  if (!Permitted(post, focused)) return std::nullopt;
  latest_[post.identifier] = post;
  return NotificationTicket{epoch_, std::move(post)};
}

bool NotificationGate::Current(const NotificationTicket& ticket, bool focused) {
  UpdateFocus(focused);
  const auto current = latest_.find(ticket.post.identifier);
  return ticket.epoch == epoch_ && current != latest_.end() &&
         current->second.scope == ticket.post.scope &&
         current->second.target == ticket.post.target &&
         current->second.marker == ticket.post.marker &&
         Permitted(ticket.post, focused);
}

void NotificationGate::Finish(const NotificationTicket& ticket) {
  const auto current = latest_.find(ticket.post.identifier);
  if (ticket.epoch == epoch_ && current != latest_.end() &&
      current->second.scope == ticket.post.scope &&
      current->second.target == ticket.post.target &&
      current->second.marker == ticket.post.marker) {
    latest_.erase(current);
  }
}

void NotificationGate::MarkViewed(const std::vector<std::string>& markers) {
  if (disposed_ || !scope_) return;
  const std::set<std::string> read(markers.begin(), markers.end());
  // Invalidate pending callbacks permanently, even after the bounded viewed
  // history eventually evicts this marker. Newer replacement cards survive.
  for (auto item = latest_.begin(); item != latest_.end();) {
    if (read.count(item->second.marker) != 0) item = latest_.erase(item);
    else ++item;
  }
  for (const auto& marker : markers) {
    const SeenMarker key{*scope_, marker};
    if (!Contains(viewed_, key)) Append(viewed_, key, kViewedLimit);
  }
}

bool NotificationGate::CanRemove(const std::string& identifier,
                                 const std::set<std::string>& markers) const {
  if (disposed_) return false;
  const auto current = latest_.find(identifier);
  return current == latest_.end() || markers.count(current->second.marker) != 0;
}

void NotificationGate::Forget(const std::string& target) {
  for (auto item = latest_.begin(); item != latest_.end();) {
    if (item->second.target == target) item = latest_.erase(item);
    else ++item;
  }
}

void NotificationGate::Clear() {
  ++epoch_;
  latest_.clear();
  actions_.clear();
}

bool NotificationGate::Enqueue(NotificationAction action) {
  if (disposed_ || action.scope.empty() || action.target.empty() ||
      (bound_ && (!scope_ || action.scope != *scope_)) || Contains(handled_, action)) {
    return false;
  }
  Append(handled_, action, kHandledLimit);
  Append(actions_, std::move(action), kActionLimit);
  return true;
}

std::vector<NotificationAction> NotificationGate::TakeActions() {
  std::vector<NotificationAction> result(actions_.begin(), actions_.end());
  actions_.clear();
  return result;
}

BadgeTicket NotificationGate::BeginBadgeUpdate() {
  return {epoch_, ++badge_revision_};
}

bool NotificationGate::CurrentBadgeUpdate(BadgeTicket ticket) const {
  return !disposed_ && ticket.epoch == epoch_ && ticket.revision == badge_revision_;
}

void NotificationGate::Dispose() {
  if (disposed_) return;
  Clear();
  disposed_ = true;
  enabled_ = false;
  bound_ = true;
  scope_.reset();
  suppressed_.clear();
  viewed_.clear();
  handled_.clear();
}
}  // namespace desktop_services
