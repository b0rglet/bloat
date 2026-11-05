import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xml/xml.dart';

import 'tool_runtime.dart';

Object _value(XmlElement element) {
  final children = element.childElements.toList();
  switch (element.name.local) {
    case 'dict':
      if (children.length.isOdd) {
        throw const FormatException('Invalid plist dictionary.');
      }
      final result = <String, dynamic>{};
      for (var i = 0; i < children.length; i += 2) {
        if (children[i].name.local != 'key' ||
            result.containsKey(children[i].innerText)) {
          throw const FormatException('Invalid or duplicate plist key.');
        }
        result[children[i].innerText] = _value(children[i + 1]);
      }
      return result;
    case 'array':
      return children.map(_value).toList();
    case 'string':
    case 'key':
      return element.innerText;
    case 'integer':
      return int.parse(element.innerText.trim());
    case 'real':
      return double.parse(element.innerText.trim());
    case 'true':
      return true;
    case 'false':
      return false;
    case 'data':
      return base64Decode(element.innerText.replaceAll(RegExp(r'\s'), ''));
    case 'date':
      return DateTime.parse(element.innerText);
    default:
      throw FormatException('Unsupported plist value: ${element.name.local}.');
  }
}

Map<String, dynamic> parsePlist(String text) {
  final document = XmlDocument.parse(text);
  final root = document.rootElement;
  if (root.name.local != 'plist' || root.childElements.length != 1) {
    throw const FormatException('Invalid property list.');
  }
  final value = _value(root.childElements.single);
  if (value is! Map<String, dynamic>) {
    throw const FormatException('A plist dictionary is required.');
  }
  return value;
}

void _write(XmlBuilder builder, Object? value) {
  if (value is Map) {
    builder.element(
      'dict',
      nest: () {
        for (final entry in value.entries) {
          builder.element('key', nest: entry.key.toString());
          _write(builder, entry.value);
        }
      },
    );
  } else if (value is Uint8List) {
    builder.element('data', nest: base64Encode(value));
  } else if (value is List) {
    builder.element(
      'array',
      nest: () {
        for (final item in value) {
          _write(builder, item);
        }
      },
    );
  } else if (value is bool) {
    builder.element(value ? 'true' : 'false');
  } else if (value is int) {
    builder.element('integer', nest: '$value');
  } else if (value is double) {
    builder.element('real', nest: '$value');
  } else if (value is DateTime) {
    // Apple's property-list parser accepts whole UTC seconds, matching the
    // prior writer's plist date representation.
    builder.element(
      'date',
      nest: value.toUtc().toIso8601String().replaceFirst(
        RegExp(r'\.\d+Z$'),
        'Z',
      ),
    );
  } else if (value is String) {
    builder.element('string', nest: value);
  } else {
    throw FormatException('Unsupported plist value: ${value.runtimeType}.');
  }
}

String encodePlist(Map<String, dynamic> value) {
  final builder = XmlBuilder();
  builder.processing('xml', 'version="1.0" encoding="UTF-8"');
  builder.element(
    'plist',
    attributes: {'version': '1.0'},
    nest: () => _write(builder, value),
  );
  return '${builder.buildDocument().toXmlString(pretty: true)}\n';
}

Future<Map<String, dynamic>> readPlist(File file) async {
  final bytes = await file.readAsBytes();
  if (bytes.length >= 6 &&
      ascii.decode(bytes.take(6).toList(), allowInvalid: true) == 'bplist') {
    return parsePlist(
      await capture([
        '/usr/bin/plutil',
        '-convert',
        'xml1',
        '-o',
        '-',
        '--',
        file.path,
      ]),
    );
  }
  return parsePlist(utf8.decode(bytes));
}

Future<void> writePlist(File file, Map<String, dynamic> value) async {
  await file.parent.create(recursive: true);
  await file.writeAsString(encodePlist(value), flush: true);
}
