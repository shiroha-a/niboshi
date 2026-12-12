// チャット画面（ヘッダー・タイムライン・コンポーザ）。

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

import '../../app/navigation.dart';
import '../../app/responsive.dart';
import '../../app/theme.dart';
import '../../app/ui_action.dart';
import '../../app/widgets/mv_card.dart';
import '../../core/client_manager.dart';
import '../spaces/space_tree.dart';
import 'composer.dart';
import 'message_grouping.dart';
import 'message_tile.dart';
import 'timeline_controller.dart';

class ChatView extends ConsumerWidget {
  const ChatView({
    super.key,
    required this.roomId,
    this.onOpenDrawer,
    this.onOpenMembers,
    this.sidePane = false,
    this.onCloseSidePane,
    this.onExpandFromSidePane,
  });

  final String roomId;

  /// モバイルでヘッダーのメニューボタンを押したとき。
  final VoidCallback? onOpenDrawer;
  final VoidCallback? onOpenMembers;

  /// ボイス通話横のチャットサイドペインとして表示するか。
  final bool sidePane;
  final VoidCallback? onCloseSidePane;
  final VoidCallback? onExpandFromSidePane;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final client = ref.watch(clientProvider);
    ref.watch(syncTickProvider);
    final room = client.getRoomById(RoomId(roomId));
    if (room == null) {
      return const Center(child: Text('ルームが見つかりません', style: MvText.dim));
    }
    if (room.membership == Membership.invite) {
      return _InviteView(room: room);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (sidePane)
          _SidePaneChatHeader(
            room: room,
            onExpand: onExpandFromSidePane,
            onClose: onCloseSidePane,
          )
        else
          ChatHeader(
            room: room,
            onOpenDrawer: onOpenDrawer,
            onOpenMembers: onOpenMembers,
          ),
        const Divider(),
        Expanded(child: _TimelineList(roomId: roomId)),
        Padding(
          padding: sidePane
              ? const EdgeInsets.fromLTRB(10, 6, 10, 10)
              : const EdgeInsets.fromLTRB(14, 6, 14, 14),
          child: Composer(key: ValueKey('composer:$roomId'), room: room),
        ),
      ],
    );
  }
}

class _SidePaneChatHeader extends StatelessWidget {
  const _SidePaneChatHeader({
    required this.room,
    this.onExpand,
    this.onClose,
  });

  final Room room;
  final VoidCallback? onExpand;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 56,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: [
            const Icon(
              Icons.chat_bubble_outline,
              size: 18,
              color: MvColors.accentBright,
            ),
            const SizedBox(width: 8),
            const Flexible(
              child: Text(
                '通話チャット',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: MvText.header,
              ),
            ),
            if (room.encrypted) ...[
              const SizedBox(width: 8),
              const MvTag('E2EE', icon: Icons.lock_outline),
            ],
            const Spacer(),
            if (onExpand != null)
              MvRoundButton(
                icon: Icons.open_in_full,
                tooltip: 'チャットを全画面で開く',
                size: 32,
                iconSize: 16,
                onPressed: onExpand,
              ),
            if (onClose != null) ...[
              const SizedBox(width: 6),
              MvRoundButton(
                icon: Icons.close,
                tooltip: 'チャットサイドペインを閉じる',
                size: 32,
                iconSize: 16,
                onPressed: onClose,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class ChatHeader extends ConsumerWidget {
  const ChatHeader({super.key, required this.room, this.onOpenDrawer, this.onOpenMembers});
  final Room room;
  final VoidCallback? onOpenDrawer;
  final VoidCallback? onOpenMembers;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final compact = isCompactLayout(context);
    final nav = ref.watch(navProvider);
    final voice = isVoiceRoom(room);
    final title = room.getLocalizedDisplayname();
    return SizedBox(
      height: 56,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(children: [
          if (onOpenDrawer != null)
            IconButton(onPressed: onOpenDrawer, icon: const Icon(Icons.menu)),
          if (room.isDirectChat)
            const Icon(Icons.alternate_email, size: 20, color: MvColors.textDim)
          else if (voice)
            const Icon(Icons.volume_up, size: 20, color: MvColors.accentBright)
          else
            const Text('#',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: MvColors.accentBright)),
          const SizedBox(width: 8),
          Flexible(
            child: Text(title,
                overflow: TextOverflow.ellipsis,
                style: MvText.header.copyWith(fontSize: 16)),
          ),
          if (room.encrypted) ...[
            const SizedBox(width: 8),
            const MvTag('E2EE', icon: Icons.lock_outline),
          ],
          if (!compact && room.topic.isNotEmpty) ...[
            const SizedBox(width: 12),
            Flexible(
              flex: 2,
              child: Text(room.topic,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: MvText.dim.copyWith(fontSize: 12)),
            ),
          ],
          const Spacer(),
          if (voice)
            MvRoundButton(
              icon: Icons.graphic_eq,
              tooltip: '通話画面',
              onPressed: () => ref.read(navProvider.notifier).setMainView(MainView.voice),
            ),
          const SizedBox(width: 6),
          MvRoundButton(
            icon: Icons.forum_outlined,
            tooltip: 'スレッド',
            active: false,
            foreground: nav.rightPanel == RightPanel.thread ? MvColors.accentBright : MvColors.text,
            onPressed: () => ref.read(navProvider.notifier).setRightPanel(RightPanel.thread),
          ),
          const SizedBox(width: 6),
          _MembersToggle(onOpenMembers: onOpenMembers),
        ]),
      ),
    );
  }
}

class _MembersToggle extends ConsumerWidget {
  const _MembersToggle({this.onOpenMembers});
  final VoidCallback? onOpenMembers;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final nav = ref.watch(navProvider);
    final on = nav.showRightPanel && nav.rightPanel == RightPanel.members;
    return Material(
      color: on ? MvColors.accentSurface : MvColors.input,
      shape: CircleBorder(side: BorderSide(color: on ? MvColors.accentBright : Colors.transparent)),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onOpenMembers ??
            () {
              final n = ref.read(navProvider.notifier);
              if (nav.rightPanel != RightPanel.members) {
                n.setRightPanel(RightPanel.members);
              } else {
                n.toggleRightPanel();
              }
            },
        child: Tooltip(
          message: 'メンバー',
          child: SizedBox.square(
            dimension: 34,
            child: Icon(Icons.group_outlined, size: 18, color: on ? MvColors.accentBright : MvColors.text),
          ),
        ),
      ),
    );
  }
}

class _TimelineList extends ConsumerStatefulWidget {
  const _TimelineList({required this.roomId});
  final String roomId;

  @override
  ConsumerState<_TimelineList> createState() => _TimelineListState();
}

class _TimelineListState extends ConsumerState<_TimelineList> {
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  TimelineNotifier get _notifier => ref.read(timelineProvider(widget.roomId).notifier);

  void _onScroll() {
    if (!_scroll.hasClients) return;
    // reverse: true なので maxScrollExtent が一番古い側。
    if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 600) {
      unawaited(_notifier.loadMore());
    }
    if (_scroll.position.pixels < 40) unawaited(_notifier.markRead());
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(timelineProvider(widget.roomId));
    return switch (async) {
      AsyncData(:final value) => _buildList(value),
      AsyncError(:final error) => Center(child: Text('読み込めません: $error', style: MvText.dim)),
      _ => const Center(child: CircularProgressIndicator()),
    };
  }

  Widget _buildList(TimelineData data) {
    final rows = data.rows.reversed.toList();
    final threads = data.threadReplies;
    // 開いたら既読にする。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && (!_scroll.hasClients || _scroll.position.pixels < 40)) {
        unawaited(_notifier.markRead());
      }
    });
    final canLoadMore = data.timeline.canRequestHistory;
    return ListView.builder(
      controller: _scroll,
      reverse: true,
      padding: const EdgeInsets.only(top: 8, bottom: 12),
      itemCount: rows.length + 1,
      itemBuilder: (context, i) {
        if (i == rows.length) {
          return Padding(
            padding: const EdgeInsets.all(16),
            child: Center(
              child: data.loadingHistory
                  ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : canLoadMore
                      ? TextButton(onPressed: _notifier.loadMore, child: const Text('過去のメッセージを読み込む'))
                      : _RoomStart(room: data.room),
            ),
          );
        }
        final row = rows[i];
        return switch (row) {
          DateSeparatorRow(:final date) => _DateSeparator(date: date),
          MessageRow(:final item, :final isGroupStart) => item.isMessage
              ? MessageTile(
                  key: ValueKey(item.value.eventId),
                  event: item.value,
                  timeline: data.timeline,
                  isGroupStart: isGroupStart,
                  threadReplies: threads[item.value.eventId] ?? const [],
                  onOpenThread: () => ref.read(navProvider.notifier).openThread(item.value.eventId),
                )
              : SystemEventTile(key: ValueKey(item.value.eventId), event: item.value),
        };
      },
    );
  }
}

class _DateSeparator extends StatelessWidget {
  const _DateSeparator({required this.date});
  final DateTime date;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(children: [
          const Expanded(child: Divider()),
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 10),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
            decoration: BoxDecoration(
              color: MvColors.cardRaised,
              borderRadius: MvRadius.brPill,
              border: Border.all(color: MvColors.border),
            ),
            child: Text(formatDateSeparator(date), style: MvText.dim),
          ),
          const Expanded(child: Divider()),
        ]),
      );
}

class _RoomStart extends StatelessWidget {
  const _RoomStart({required this.room});
  final Room room;

  @override
  Widget build(BuildContext context) => Column(children: [
        const Icon(Icons.tag, size: 40, color: MvColors.accentBright),
        const SizedBox(height: 8),
        Text('#${room.getLocalizedDisplayname()} へようこそ', style: MvText.header.copyWith(fontSize: 18)),
        const SizedBox(height: 4),
        const Text('ここがこのチャンネルの始まりです。', style: MvText.dim),
      ]);
}

class _InviteView extends ConsumerWidget {
  const _InviteView({required this.room});
  final Room room;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Center(
      child: MvCard(
        padding: const EdgeInsets.all(28),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(room.getLocalizedDisplayname(), style: MvText.header.copyWith(fontSize: 18)),
          const SizedBox(height: 8),
          const Text('このルームに招待されています。', style: MvText.dim),
          const SizedBox(height: 16),
          Row(mainAxisSize: MainAxisSize.min, children: [
            OutlinedButton(
              onPressed: () => unawaited(runUiAction(context, () async {
                // 辞退するとこの画面は破棄されるので、ref は await の前に読んでおく。
                final nav = ref.read(navProvider.notifier);
                await room.leave();
                nav.clearRoom();
              }, errorMessage: '招待を辞退できませんでした')),
              child: const Text('辞退'),
            ),
            const SizedBox(width: 12),
            FilledButton(
                onPressed: () => unawaited(runUiAction(context, () => room.join(),
                    errorMessage: 'ルームに参加できませんでした')),
                child: const Text('参加')),
          ]),
        ]),
      ),
    );
  }
}
