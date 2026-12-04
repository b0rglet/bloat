import 'package:bloat/features/composer/slash_commands.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final all = slashCommands(conversationTools: true, polls: true);
  List<String> names(List<SlashCommand> commands) => [
    for (final command in commands) command.name,
  ];

  test('commands complete while their name is being typed', () {
    expect(names(completeSlashCommand('/', all)), [
      'me',
      'slap',
      'dm',
      'invite',
      'join',
      'time',
      'topic',
      'poll',
    ]);
    expect(names(completeSlashCommand('/s', all)), ['slap']);
    expect(names(completeSlashCommand('/t', all)), ['time', 'topic']);
    expect(names(completeSlashCommand('/me', all)), ['me']);
    for (final text in ['/me ', '//', '//me', 'hello', '/x', '']) {
      expect(completeSlashCommand(text, all), isEmpty, reason: text);
    }
  });

  test('an account offers only the commands it supports', () {
    expect(names(slashCommands(conversationTools: false, polls: true)), [
      'poll',
    ]);
    expect(slashCommands(conversationTools: false, polls: false), isEmpty);
  });

  test('a person command completes the name at the end of the line', () {
    final person = slashCommandPerson('/slap Ri', 8, all)!;
    expect(person.command.name, 'slap');
    expect(person.start, 6);
    expect(person.query, 'Ri');
    expect(slashCommandPerson('/dm ', 4, all)?.query, '');
    // A full mention completes as a mention; other commands take no person.
    expect(slashCommandPerson('/slap @ri', 9, all), isNull);
    expect(slashCommandPerson('/invite ri', 10, all), isNull);
    expect(slashCommandPerson('/me ri', 6, all), isNull);
    // Only a caret at the end, on one name.
    expect(slashCommandPerson('/slap Ri', 7, all), isNull);
    expect(slashCommandPerson('/slap River Song', 16, all), isNull);
  });
}
