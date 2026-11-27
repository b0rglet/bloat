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
  assert(XmlText("IRC \x02" "bold\x02 and ESC\x1b with <markup>") ==
         "IRC bold and ESC with &lt;markup&gt;");
  for (unsigned char control = 0; control < 32; ++control) {
    const auto text = std::string("before") + static_cast<char>(control) + "after";
    const bool legal = control == '\t' || control == '\n' || control == '\r';
    assert(XmlText(text) == (legal ? text : "beforeafter"));
  }
  assert(XmlText("\xef\xbf\xbe<&\xef\xbf\xbf") == "&lt;&amp;");
  const std::string unicode =
      "caf\xc3\xa9 \xe6\xa3\x80\xe9\xaa\x8c \xf0\x9f\x9a\x80 "
      "\xef\xbf\xbd \xef\xbb\xbf \xf0\x9f\xbf\xbe \x7f\xc2\x85";
  assert(XmlText(unicode) == unicode);
  assert(XmlText("\tline one\r\nline two\t") == "\tline one\r\nline two\t");
  assert(XmlText(std::string(8192, 'x')) == std::string(8192, 'x'));
  assert(XmlText(std::string(8192, '\x1b')).empty());
  failed = false;
  try {
    XmlText(std::string(8193, '\x1b'));
  } catch (const StoreFailure& error) {
    failed = error.code() == StoreError::kLimit;
  }
  assert(failed);
  // Notification text over the toast budget is shortened at a character
  // boundary with an ellipsis instead of being refused (F073).
  const std::string ellipsis = "\xe2\x80\xa6";
  assert(ClipUtf8("short", 8192) == "short");
  assert(ClipUtf8(std::string(8192, 'x'), 8192) == std::string(8192, 'x'));
  assert(ClipUtf8(std::string(8193, 'x'), 8192) ==
         std::string(8189, 'x') + ellipsis);
  for (std::size_t pad = 0; pad < 4; ++pad) {
    // A four-byte emoji straddling every possible cut position.
    std::string text = std::string(8186 + pad, 'a');
    for (int i = 0; i < 4; ++i) text += "\xf0\x9f\x9a\x80";
    const auto clipped = ClipUtf8(text, 8192);
    assert(clipped.size() <= 8192);
    assert(clipped.size() >= 3 &&
           clipped.compare(clipped.size() - 3, 3, ellipsis) == 0);
    const auto kept = clipped.substr(0, clipped.size() - 3);
    assert(text.compare(0, kept.size(), kept) == 0);
    const auto next = static_cast<unsigned char>(text[kept.size()]);
    assert((next & 0xc0) != 0x80);
    assert(XmlText(clipped).size() >= clipped.size());
  }
  assert(ClipUtf8("abcdef", 2).empty());
  Activation action{
      ActivationKind::kNotification, "scope", "target", "marker", {}};
  auto parsed = ParseActivationArgument(ActivationArgument(action));
  assert(parsed && parsed->scope == "scope" && parsed->target == "target" &&
         parsed->marker == "marker");
  assert(!ParseActivationArgument("ds1:gg"));
  assert(!ParseActivationArgument("ds1:0"));
  std::cout << "Desktop wire, XML and strict legacy JSON tests passed.\n";
}
