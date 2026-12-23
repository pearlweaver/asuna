import 'package:flutter/material.dart';

import 'package:asuna/ui/theme/sao_theme.dart';

/// A floating one-column menu of the call's one-tap actions.
///
/// Used for both Emotes and Reactions: the caller owns where the items come
/// from (the avatar page's gesture list; the daemon's reaction tags), this
/// only renders and reports a pick.
class CallMenuSheet extends StatelessWidget {
  const CallMenuSheet({
    super.key,
    required this.title,
    required this.items,
    required this.emptyLabel,
    required this.onSelected,
  });

  final String title;
  final List<String> items;

  /// Shown instead of the list when there is nothing to offer (the avatar is
  /// not ready, the daemon is unreachable).
  final String emptyLabel;

  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final sao = context.sao;
    return Container(
      key: ValueKey('call-menu-$title'),
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * .6,
      ),
      decoration: BoxDecoration(
        color: sao.panel,
        border: Border(top: BorderSide(color: sao.hairlineStrong)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 6, 4),
              child: Row(
                children: [
                  Text(
                    title.toUpperCase(),
                    style: TextStyle(
                      fontFamily: 'SAOUI',
                      fontSize: 12,
                      letterSpacing: 2,
                      color: sao.text,
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    key: const ValueKey('call-menu-close'),
                    onPressed: () => Navigator.of(context).maybePop(),
                    child: Text(
                      'CLOSE',
                      style: TextStyle(
                        fontFamily: 'SAOUI',
                        fontSize: 10,
                        color: sao.muted,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (items.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 16),
                child: Text(
                  emptyLabel,
                  key: const ValueKey('call-menu-empty'),
                  style: TextStyle(
                    fontFamily: 'SAOUI',
                    fontSize: 11,
                    color: sao.muted,
                  ),
                ),
              )
            else
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final item in items)
                      GestureDetector(
                        key: ValueKey('call-menu-item-$item'),
                        behavior: HitTestBehavior.opaque,
                        onTap: () => onSelected(item),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            border: Border(
                              top: BorderSide(color: sao.hairline),
                            ),
                          ),
                          child: Text(
                            item,
                            style: TextStyle(
                              fontFamily: 'SAOUI',
                              fontSize: 13,
                              color: sao.text,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Opens [CallMenuSheet]; a pick closes the menu before [onSelected] runs so
/// the forced action is never hidden under the sheet.
Future<void> showCallMenu(
  BuildContext context, {
  required String title,
  required List<String> items,
  required String emptyLabel,
  required ValueChanged<String> onSelected,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (sheetContext) => CallMenuSheet(
      title: title,
      items: items,
      emptyLabel: emptyLabel,
      onSelected: (item) {
        Navigator.of(sheetContext).maybePop();
        onSelected(item);
      },
    ),
  );
}
