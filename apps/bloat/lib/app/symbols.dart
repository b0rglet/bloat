import 'package:cupertino_ui/cupertino_ui.dart';

enum BloatSymbol {
  search,
  compose,
  switcher,
  chevronDown,
  settings,
  appearance,
  signOut,
  info,
  lock,
  channel,
  person,
  attach,
  send,
  more,
  close,
  sidebar,
}

class BloatSymbolIcon extends StatelessWidget {
  const BloatSymbolIcon(this.symbol, {super.key, this.size = 17, this.color});
  final BloatSymbol symbol;
  final double size;
  final Color? color;
  @override
  Widget build(BuildContext context) => Icon(
    switch (symbol) {
      BloatSymbol.search => CupertinoIcons.search,
      BloatSymbol.compose => CupertinoIcons.square_pencil,
      BloatSymbol.switcher => CupertinoIcons.chevron_up_chevron_down,
      BloatSymbol.chevronDown => CupertinoIcons.chevron_down,
      BloatSymbol.settings => CupertinoIcons.gear,
      BloatSymbol.appearance => CupertinoIcons.circle_lefthalf_fill,
      BloatSymbol.signOut => CupertinoIcons.arrow_right_square,
      BloatSymbol.info => CupertinoIcons.info_circle,
      BloatSymbol.lock => CupertinoIcons.lock,
      BloatSymbol.channel => CupertinoIcons.number,
      BloatSymbol.person => CupertinoIcons.person,
      BloatSymbol.attach => CupertinoIcons.paperclip,
      BloatSymbol.send => CupertinoIcons.arrow_up,
      BloatSymbol.more => CupertinoIcons.ellipsis,
      BloatSymbol.close => CupertinoIcons.xmark,
      BloatSymbol.sidebar => CupertinoIcons.sidebar_left,
    },
    size: size,
    color: color,
  );
}
