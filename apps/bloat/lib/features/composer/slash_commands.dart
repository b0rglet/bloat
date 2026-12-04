/// A slash command the composer completes and describes.
class SlashCommand {
  const SlashCommand(
    this.name, {
    this.argument,
    required this.description,
    this.people = false,
  });

  /// The command without its slash, such as `me`.
  final String name;

  /// What follows the command, such as `<action>`, or null when nothing does.
  final String? argument;
  final String description;

  /// Its argument names someone in the room, so members are suggested for it.
  final bool people;

  String get command => '/$name';
}

const _conversationCommands = [
  SlashCommand(
    'me',
    argument: '<action>',
    description: 'Say what you are doing: * You wave',
  ),
  SlashCommand(
    'slap',
    argument: '<name>',
    description: 'Slap someone around a bit with a large trout',
    people: true,
  ),
  SlashCommand(
    'dm',
    argument: '<@user:server>',
    description: 'Start a direct message',
    people: true,
  ),
  SlashCommand(
    'invite',
    argument: '<@user:server>',
    description: 'Invite someone to this room',
  ),
  SlashCommand(
    'join',
    argument: '<#room:server>',
    description: 'Join a room by its address or ID',
  ),
  SlashCommand(
    'time',
    argument: '<date and time> [| message]',
    description: 'Send a time everyone sees in their own zone',
  ),
  SlashCommand(
    'topic',
    argument: '<topic>',
    description: "Change this room's topic",
  ),
];

const _poll = SlashCommand('poll', description: 'Create a poll');

/// The commands an account offers: conversation commands need its tools.
List<SlashCommand> slashCommands({
  required bool conversationTools,
  required bool polls,
}) => [if (conversationTools) ..._conversationCommands, if (polls) _poll];

/// Commands that complete [text], a command name being typed: a slash and no
/// space yet. A doubled slash sends a literal one, so it completes nothing.
List<SlashCommand> completeSlashCommand(
  String text,
  List<SlashCommand> commands,
) {
  if (!text.startsWith('/') ||
      text.startsWith('//') ||
      text.contains(RegExp(r'\s'))) {
    return const [];
  }
  return [
    for (final command in commands)
      if (command.command.startsWith(text)) command,
  ];
}

final _personArgument = RegExp(r'^/(\w+) +(\S*)$');

/// The command whose person argument the caret is completing in [text], and
/// that argument's offset and text, if any.
({SlashCommand command, int start, String query})? slashCommandPerson(
  String text,
  int caret,
  List<SlashCommand> commands,
) {
  if (caret != text.length) return null;
  final match = _personArgument.firstMatch(text);
  if (match == null) return null;
  final command = commands
      .where((command) => command.people && command.name == match.group(1))
      .firstOrNull;
  final query = match.group(2)!;
  if (command == null || query.startsWith('@')) return null;
  return (command: command, start: text.length - query.length, query: query);
}
