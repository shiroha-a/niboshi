// メッセージのアクション（返信・編集・削除・リアクション・スレッド作成）。
// デスクトップはホバー時のツールバー、モバイルは長押しのボトムシート。

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

import '../../app/navigation.dart';
import '../../app/theme.dart';
import '../../app/ui_action.dart';
import 'composer_state.dart';
import 'reactions.dart';

class MessageActionsHandler {
  MessageActionsHandler(this.ref, this.event, this.timeline, {this.threadRootId});

  final WidgetRef ref;
  final Event event;
  final Timeline timeline;

  /// スレッドパネル内のメッセージなら root の ID。
  final String? threadRootId;

  Room get room => event.room;
  bool get isMine => event.senderId == room.client.userID;
  bool get canReply => room.canSendDefaultMessages;
  bool get canEdit =>
      isMine && event.type == EventTypes.Message && event.messageType == MessageTypes.Text ||
      isMine && event.messageType == MessageTypes.Emote ||
      isMine && event.messageType == MessageTypes.Notice;
  bool get canDelete => event.canRedact && !event.redacted;
  bool get canThread => threadRootId == null && canReply;
  bool get canReact => room.canSendEvent(EventTypes.Reaction);

  String get _key => composerKey(room.id, threadRootId);

  void reply() => ref.read(composerTargetProvider(_key).notifier).reply(event);
  void edit() => ref.read(composerTargetProvider(_key).notifier).edit(event);
  void openThread() => ref.read(navProvider.notifier).openThread(event.eventId);

  Future<void> react(BuildContext context) => runUiAction(context, () async {
        final emoji = await pickEmoji(context);
        if (emoji != null) await toggleReaction(event, timeline, emoji);
      }, errorMessage: 'リアクションを送れませんでした');

  Future<void> quickReact(BuildContext context, String emoji) => runUiAction(
      context, () => toggleReaction(event, timeline, emoji),
      errorMessage: 'リアクションを送れませんでした');

  Future<void> copyText() =>
      Clipboard.setData(ClipboardData(text: event.getDisplayEvent(timeline).body));

  Future<void> delete(BuildContext context) =>
      runUiAction(context, () => _confirmAndDelete(context), errorMessage: 'メッセージを削除できませんでした');

  Future<void> _confirmAndDelete(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('メッセージを削除しますか？'),
        content: const Text('削除したメッセージは元に戻せません。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('キャンセル')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: MvColors.danger, foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('削除'),
          ),
        ],
      ),
    );
    if (ok == true) await event.redactEvent();
  }
}

/// ホバー時に右上に出るツールバー（デザイン案の Bob のメッセージ）。
class HoverToolbar extends StatelessWidget {
  const HoverToolbar({super.key, required this.actions});
  final MessageActionsHandler actions;

  @override
  Widget build(BuildContext context) {
    Widget btn(IconData icon, String tip, VoidCallback onTap, {Color? color}) => Tooltip(
          message: tip,
          child: InkWell(
            borderRadius: MvRadius.brSm,
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: Icon(icon, size: 16, color: color ?? MvColors.textSoft),
            ),
          ),
        );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      decoration: BoxDecoration(
        color: MvColors.cardRaised,
        borderRadius: MvRadius.brPill,
        border: Border.all(color: MvColors.borderStrong),
        boxShadow: const [BoxShadow(color: Color(0x40000000), blurRadius: 8, offset: Offset(0, 2))],
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (actions.canReact)
          btn(Icons.add_reaction_outlined, 'リアクション', () => unawaited(actions.react(context))),
        if (actions.canReply) btn(Icons.reply, '返信', actions.reply),
        if (actions.canThread) btn(Icons.forum_outlined, 'スレッドを作成', actions.openThread),
        if (actions.canEdit) btn(Icons.edit_outlined, '編集', actions.edit),
        if (actions.canDelete)
          btn(Icons.delete_outline, '削除', () => unawaited(actions.delete(context)),
              color: MvColors.danger),
      ]),
    );
  }
}

/// モバイルの長押しメニュー。
Future<void> showMessageActionSheet(BuildContext context, MessageActionsHandler a) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: MvColors.card,
    showDragHandle: true,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: MvRadius.card)),
    builder: (context) {
      void run(FutureOr<void> Function() f) {
        Navigator.pop(context);
        unawaited(Future.sync(f));
      }

      return SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (a.canReact)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  for (final e in quickReactions)
                    InkWell(
                      customBorder: const CircleBorder(),
                      onTap: () {
                        Navigator.pop(context);
                        unawaited(a.quickReact(context, e));
                      },
                      child: CircleAvatar(
                        radius: 22,
                        backgroundColor: MvColors.input,
                        child: Text(e, style: const TextStyle(fontSize: 20)),
                      ),
                    ),
                ],
              ),
            ),
          if (a.canReact)
            ListTile(
                leading: const Icon(Icons.add_reaction_outlined),
                title: const Text('リアクションを選ぶ'),
                onTap: () {
                  Navigator.pop(context);
                  unawaited(a.react(context));
                }),
          if (a.canReply)
            ListTile(leading: const Icon(Icons.reply), title: const Text('返信'), onTap: () => run(a.reply)),
          if (a.canThread)
            ListTile(
                leading: const Icon(Icons.forum_outlined),
                title: const Text('スレッドを作成'),
                onTap: () => run(a.openThread)),
          if (a.canEdit)
            ListTile(leading: const Icon(Icons.edit_outlined), title: const Text('編集'), onTap: () => run(a.edit)),
          ListTile(leading: const Icon(Icons.copy), title: const Text('テキストをコピー'), onTap: () => run(a.copyText)),
          if (a.canDelete)
            ListTile(
              leading: const Icon(Icons.delete_outline, color: MvColors.danger),
              title: const Text('削除', style: TextStyle(color: MvColors.danger)),
              onTap: () {
                Navigator.pop(context);
                unawaited(a.delete(context));
              },
            ),
        ]),
      );
    },
  );
}
