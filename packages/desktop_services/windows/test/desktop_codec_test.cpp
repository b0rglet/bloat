#include "desktop_codec.h"
#include <cstdlib>
#include <iostream>
using namespace desktop_services;
// Always evaluated, including MSVC Release builds with NDEBUG.
void assert(bool value) {
  if (!value) {
    std::cerr << "Desktop codec assertion failed.\n";
    std::exit(1);
  }
}
int main() {
  auto json = [](const std::string& value) {
    return DecodeLegacyRecords(StoreBytes(value.begin(), value.end()));
  };
  assert(json(" {\"a\":\"b\",\"emoji\":\"\\ud83d\\ude80\"} ").at("emoji") ==
         "\xf0\x9f\x9a\x80");
  assert(json("{}").empty());
  for (const auto& bad :
       {"{\"a\":\"b\",\"a\":\"c\"}", "{\"a\":null}", "{\"a\":\"\\ud800\"}",
        "{\"a\":\"\\udc00\"}", "{\"a\":\"b\",}", "{}x", "[]", "{\"\":\"x\"}",
        "{\"desktop_services.foo\":\"x\"}"}) {
    bool failed = false;
    try {
      json(bad);
    } catch (const StoreFailure&) {
      failed = true;
    }
    assert(failed);
  }
  std::vector<std::string> fields{"a", std::string("b\0c", 3), ""};
  assert(DecodeFields(EncodeFields(fields), 3) == fields);
  bool failed = false;
  try {
    DecodeFields(EncodeFields(fields), 2);
  } catch (const StoreFailure&) {
    failed = true;
  }
  assert(failed);
  assert(XmlText("a<&\"'\n>") == "a&lt;&amp;&quot;&apos;\n&gt;");
  Activation action{
      ActivationKind::kNotification, "scope", "target", "marker", {}};
  auto parsed = ParseActivationArgument(ActivationArgument(action));
  assert(parsed && parsed->scope == "scope" && parsed->target == "target" &&
         parsed->marker == "marker");
  assert(!ParseActivationArgument("ds1:gg"));
  assert(!ParseActivationArgument("ds1:0"));
  std::cout << "Desktop wire, XML and strict legacy JSON tests passed.\n";
}
