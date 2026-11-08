#include "../startup_router.h"

#include <cstdlib>
#include <iostream>

using namespace desktop_services;
namespace {
void Check(bool value, const char* message) {
  if (!value) { std::cerr << message << '\n'; std::exit(1); }
}
Activation Notification(std::string marker, std::string scope = "account") {
  return {ActivationKind::kNotification, std::move(scope), "opaque-room", std::move(marker), {}};
}
Activation Browser(std::string uri) { return {ActivationKind::kBrowser, {}, {}, {}, std::move(uri)}; }
const Activation show{ActivationKind::kShow, {}, {}, {}, {}};
const std::string callback = "dev.slopbot.bloat:/auth/callback";
}  // namespace

int main() {
  {
    NotificationGate notifications;
    StartupRouter router(notifications, true);
    Check(router.Receive(Notification("cold-a", "a")) == ActivationResult::kAccepted, "first cold activation accepted");
    Check(router.Receive(Notification("cold-b", "b")) == ActivationResult::kAccepted, "second cold activation accepted");
    router.EngineReady();
    router.BindScopes({"a", "b"});
    Check(router.TakeNotifications().size() == 2, "both restored owners receive cold activations");
    router.BindScopes({"b"});
    Check(router.Receive(Notification("late-a", "a")) == ActivationResult::kRejected, "signed-out scope cannot reactivate");
    Check(router.Receive(Notification("live-b", "b")) == ActivationResult::kAccepted, "remaining owner activates normally");
  }
  for (const auto result : {ActivationResult::kAccepted, ActivationResult::kRejected,
                            ActivationResult::kUnavailable, ActivationResult::kNotPrimary}) {
    const auto reply = EncodeHandoffReply(result);
    const std::vector<std::uint8_t> bytes(reply.begin(), reply.end());
    const auto status = DecodeHandoffReply(bytes);
    const auto expected = result == ActivationResult::kAccepted ? HandoffStatus::kAccepted :
        result == ActivationResult::kRejected ? HandoffStatus::kRejected : HandoffStatus::kUnavailable;
    Check(status == expected, "handoff reply misreported acceptance");
    for (std::size_t length = 0; length != bytes.size(); ++length) {
      Check(!DecodeHandoffReply({bytes.begin(), bytes.begin() + length}), "truncated acknowledgement accepted");
    }
    auto invalid = bytes;
    invalid.push_back(0);
    Check(!DecodeHandoffReply(invalid), "trailing acknowledgement bytes accepted");
    invalid = bytes;
    invalid[4] = 4;
    Check(!DecodeHandoffReply(invalid), "unknown acknowledgement status accepted");
    invalid = bytes;
    invalid[3] = 0x32;
    Check(!DecodeHandoffReply(invalid), "unknown acknowledgement version accepted");
  }
  for (const auto& activation : {show, Notification("marker"), Notification("\xc3\xa9"),
                                Browser(callback + "?code=synthetic&state=opaque")}) {
    const auto encoded = EncodeActivation(activation);
    Check(encoded.has_value(), "valid activation did not encode");
    const auto decoded = DecodeActivation(*encoded);
    Check(decoded && decoded->kind == activation.kind && decoded->scope == activation.scope &&
          decoded->target == activation.target && decoded->marker == activation.marker && decoded->uri == activation.uri,
          "activation wire did not round trip");
    for (std::size_t length = 0; length < encoded->size(); ++length) {
      Check(!DecodeActivation({encoded->begin(), encoded->begin() + length}), "truncated frame accepted");
    }
    auto trailing = *encoded;
    trailing.push_back(0);
    Check(!DecodeActivation(trailing), "trailing frame data accepted");
    auto oversized = *encoded;
    for (std::size_t i = 8; i != 12; ++i) oversized[i] = 0xff;
    Check(!DecodeActivation(oversized), "unbounded field accepted");
    oversized.resize(kMaxActivationBytes + 1);
    Check(!DecodeActivation(oversized), "unbounded packet accepted");
  }
  for (const auto& invalid : {std::string("\xc0\xaf", 2), std::string("\xed\xa0\x80", 3),
                              std::string("\xf4\x90\x80\x80", 4), std::string("a\0b", 3), std::string("\x80", 1)}) {
    Check(!EncodeActivation(Notification(invalid)), "invalid UTF-8/control character accepted");
  }
  {
    NotificationGate gate;
    StartupRouter secondary(gate, false);
    secondary.EngineReady();
    secondary.BindScope("account");
    Check(secondary.Receive(show) == ActivationResult::kNotPrimary, "secondary process became an owner");
    Check(!secondary.BeginBrowser(callback) && !secondary.TakeShow(), "secondary process started UI work");
  }
  {
    NotificationGate gate;
    StartupRouter primary(gate, true);
    Check(primary.Receive(Notification("cold")) == ActivationResult::kAccepted, "cold notification was lost");
    Check(primary.Receive(Notification("foreign", "other")) == ActivationResult::kAccepted, "cold buffering failed");
    primary.Receive(show);
    primary.Receive(show);
    Check(!primary.TakeShow() && primary.TakeNotifications().empty(), "activation escaped before engine ready");
    primary.EngineReady();
    Check(primary.TakeShow() && !primary.TakeShow(), "show requests should coalesce");
    Check(primary.TakeNotifications().empty(), "notification escaped before scope restore");
    primary.BindScope("account");
    const auto actions = primary.TakeNotifications();
    Check(actions.size() == 1 && actions[0].marker == "cold", "restored scope did not filter cold activations");
    Check(primary.Receive(Notification("cold")) == ActivationResult::kRejected, "duplicate notification replayed");
    Check(!primary.TakeShow(), "rejected notification activated the window");
    Check(primary.Receive(Notification("live")) == ActivationResult::kAccepted && primary.TakeShow(),
          "accepted notification did not restore the window");
    Check(primary.TakeNotifications().size() == 1, "live notification action was lost");
    primary.BindScope(std::nullopt);
    Check(primary.Receive(Notification("after-logout")) == ActivationResult::kRejected, "logout allowed navigation");
    primary.BindScope("account");
    primary.Receive(Notification("before-quit"));
    primary.BeginQuit();
    Check(primary.Receive(show) == ActivationResult::kUnavailable, "quit acknowledged an undeliverable activation");
    Check(primary.TakeNotifications().empty(), "quit dispatched a notification");
    primary.CancelQuit();
    Check(primary.TakeNotifications().size() == 1, "cancelled quit lost an existing activation");
    primary.Dispose();
    primary.CancelQuit();
    primary.EngineReady();
    Check(primary.Receive(show) == ActivationResult::kUnavailable, "disposed router revived");
  }
  {
    NotificationGate gate;
    StartupRouter primary(gate, true);
    for (int i = 0; i != 100; ++i) primary.Receive(Notification(std::to_string(i)));
    primary.EngineReady();
    primary.BindScope("account");
    const auto actions = primary.TakeNotifications();
    Check(actions.size() == 32 && actions.front().marker == "68", "cold action queue is unbounded or reordered");
  }
  {
    NotificationGate gate;
    StartupRouter primary(gate, true);
    Check(!primary.BeginBrowser(callback), "authentication began without an engine");
    primary.EngineReady();
    Check(primary.Receive(Browser(callback + "?code=synthetic")) == ActivationResult::kRejected,
          "unsolicited browser URL created a pending request");
    Check(!primary.BeginBrowser(callback + "?state=fixed"), "query-bearing callback registration accepted");
    Check(primary.BeginBrowser(callback) && !primary.BeginBrowser(callback), "overlapping browser requests accepted");
    for (const auto& uri : {
           "other:/auth/callback?code=synthetic", "dev.slopbot.bloat://other/auth/callback",
           "dev.slopbot.bloat:/auth/callback/extra", "dev.slopbot.bloat:/auth/%63allback",
           "dev.slopbot.bloat:/auth/callback?bad=%", "dev.slopbot.bloat:/auth/callback?bad=%00",
           "dev.slopbot.bloat://user@host/auth/callback", "dev.slopbot.bloat:/auth\\callback",
           "dev.slopbot.bloat:/auth/callback?bad=space here", "https://example.invalid/auth/callback"}) {
      Check(primary.Receive(Browser(uri)) == ActivationResult::kRejected, "foreign/malformed callback accepted");
      Check(!primary.TakeBrowser(), "rejected URL completed authentication");
    }
    const auto accepted = "DEV.SLOPBOT.BLOAT:/auth/callback?code=synthetic&state=opaque";
    Check(primary.Receive(Browser(accepted)) == ActivationResult::kAccepted, "matching route was rejected");
    Check(primary.TakeShow(), "accepted browser callback did not restore the window");
    Check(primary.Receive(Browser(accepted)) == ActivationResult::kRejected, "duplicate callback queued twice");
    Check(primary.TakeBrowser() == accepted && !primary.TakeBrowser(), "callback was lost or delivered twice");
    Check(primary.Receive(Browser(accepted)) == ActivationResult::kRejected, "settled flow accepted another callback");
    Check(primary.BeginBrowser(callback), "new browser request failed");
    primary.Receive(Browser(accepted));
    primary.CancelBrowser();
    Check(!primary.TakeBrowser(), "cancelled browser callback survived");
    Check(primary.BeginBrowser(callback), "new request after cancellation failed");
    primary.BeginQuit();
    primary.CancelQuit();
    Check(primary.Receive(Browser(accepted)) == ActivationResult::kRejected, "late callback survived quit");
  }
  std::cout << "Startup routing: framing, owner/restore gates, callback validation and shutdown passed.\n";
}
