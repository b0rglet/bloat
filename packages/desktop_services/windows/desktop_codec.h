#ifndef DESKTOP_SERVICES_WINDOWS_DESKTOP_CODEC_H_
#define DESKTOP_SERVICES_WINDOWS_DESKTOP_CODEC_H_
#include "protected_store.h"
#include "startup_router.h"
#include <map>
namespace desktop_services {
// Strict bounded legacy DPAPI JSON format. No recovery or deletion on errors.
std::map<std::string, std::string> DecodeLegacyRecords(const StoreBytes& bytes);
std::string EncodeFields(const std::vector<std::string>& fields);
std::vector<std::string> DecodeFields(const std::string& bytes,
                                      std::size_t maximum);
std::string ActivationArgument(const Activation& value);
std::optional<Activation> ParseActivationArgument(const std::string& value);
std::string XmlText(const std::string& value);
}  // namespace desktop_services
#endif
