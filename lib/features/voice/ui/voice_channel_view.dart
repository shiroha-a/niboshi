// ボイスチャンネルの画面（参加者のアバターグリッド・ビデオ配信視聴・通話コントロール）。
// ビデオ・画面共有の送信は今回は対象外（受信視聴のみ対応）。

import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:matrix/matrix.dart';

import '../../../app/navigation.dart';
import '../../../app/responsive.dart';
import '../../../app/theme.dart';
import '../../../app/widgets/mv_card.dart';
import '../../../core/client_manager.dart';
import '../../chat/unread_badges.dart';
import '../audio_settings.dart';
import '../voice_models.dart';
import '../voice_providers.dart';
import 'fullscreen_video_view.dart';
import 'participant_tile.dart';
import 'video_stream_tile.dart';
import 'video_view_helpers.dart';
import 'voice_settings_page.dart';
import 'zoomable_video_viewport.dart';

class VoiceChannelView extends ConsumerWidget {
  const VoiceChannelView({super.key, required this.roomId, this.onOpenDrawer, this.onOpenMembers});
  final String roomId;
  final VoidCallback? onOpenDrawer;
  final VoidCallback? onOpenMembers;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final client = ref.watch(clientProvider);
    final room = client.getRoomById(RoomId(roomId));
    if (room == null) return const SizedBox.shrink();
    final call = ref.watch(voiceCallStateProvider).value ?? const VoiceCallState();
    final participants = ref.watch(roomVoiceParticipantsProvider(roomId)).value ?? const [];
    final joined = call.roomId == roomId && call.isActive;
    final compact = isCompactLayout(context);
    final settings = ref.watch(audioSettingsProvider).value ?? const AudioSettings();
    final ptt = settings.inputMode == VoiceInputMode.pushToTalk;

    final streams = joined ? call.videoStreams : const <VoiceVideoStream>[];
    final focusedStream = joined && call.focusedStreamId != null
        ? streams
              .where((s) => s.streamId == call.focusedStreamId)
              .firstOrNull
        : null;

    final statusLine = joined
        ? [
            switch (call.status) {
              VoiceConnectionStatus.connected => '接続済み',
              VoiceConnectionStatus.reconnecting => '再接続中',
              _ => '接続中',
            },
            if (call.e2ee) 'E2EE',
            '${participants.length}人',
            if (streams.isNotEmpty) '配信 ${streams.length}件',
          ].join(' ・ ')
        : participants.isEmpty
            ? '誰も参加していません'
            : '${participants.length}人が参加中';

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SizedBox(
        height: 60,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(children: [
            if (onOpenDrawer != null) IconButton(onPressed: onOpenDrawer, icon: const Icon(Icons.menu)),
            const Icon(Icons.volume_up, color: MvColors.accentBright),
            const SizedBox(width: 8),
            Expanded(
              child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(room.getLocalizedDisplayname(),
                    overflow: TextOverflow.ellipsis, style: MvText.header.copyWith(fontSize: 16)),
                Text(
                  statusLine,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: MvText.dim.copyWith(color: joined ? MvColors.accentText : MvColors.textMuted),
                ),
              ]),
            ),
            _VoiceChatButton(room: room, compact: compact),
            if (onOpenMembers != null) ...[
              const SizedBox(width: 6),
              MvRoundButton(icon: Icons.group_outlined, tooltip: 'メンバー', onPressed: onOpenMembers),
            ],
          ]),
        ),
      ),
      const Divider(),
      if (call.error != null && call.roomId == roomId)
        Container(
          margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          padding: const EdgeInsets.all(10),
          decoration: const BoxDecoration(color: MvColors.dangerSurface, borderRadius: MvRadius.brLg),
          child: Text(call.error!, style: const TextStyle(fontSize: 12.5)),
        ),
      Expanded(
        child: participants.isEmpty && !joined
            ? _EmptyCall(
                onJoin: () =>
                    unawaited(ref.read(voiceControllerProvider).join(room)),
              )
            : streams.isEmpty
            ? _ParticipantGrid(participants: participants, compact: compact)
            : focusedStream != null
            ? _FocusedStreamLayout(
                roomId: roomId,
                focused: focusedStream,
                otherStreams: [
                  for (final s in streams)
                    if (s.streamId != focusedStream.streamId) s,
                ],
                participants: participants,
                compact: compact,
              )
            : _StreamSelectorLayout(
                roomId: roomId,
                streams: streams,
                participants: participants,
                compact: compact,
              ),
      ),
      if (compact)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: Material(
            color: MvColors.cardRaised,
            shape: const RoundedRectangleBorder(
                borderRadius: MvRadius.brXl, side: BorderSide(color: MvColors.border)),
            child: ListTile(
              shape: const RoundedRectangleBorder(borderRadius: MvRadius.brXl),
              leading: const Icon(Icons.chat_bubble_outline, color: MvColors.accentBright),
              title: const Text('この通話ルームのチャットを開く', style: TextStyle(fontSize: 13.5)),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => ref.read(navProvider.notifier).setMainView(MainView.chat),
            ),
          ),
        ),
      _Controls(room: room, call: call, joined: joined),
      if (joined && ptt && (compact || Platform.isAndroid))
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: _PttButton(pressed: call.pttPressed),
        ),
    ]);
  }
}

class _ParticipantGrid extends StatelessWidget {
  const _ParticipantGrid({required this.participants, required this.compact});
  final List<VoiceParticipant> participants;
  final bool compact;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final cols = compact ? 2 : (c.maxWidth / 220).floor().clamp(2, 5);
      return GridView.builder(
        padding: const EdgeInsets.all(16),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: cols,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          childAspectRatio: compact ? 1.0 : 1.15,
        ),
        itemCount: participants.length,
        itemBuilder: (_, i) => ParticipantTile(
          key: ValueKey(participants[i].key),
          participant: participants[i],
          compact: compact,
        ),
      );
    },
  );
}

/// 状態 A: 配信はあるがメイン未選択（見たい配信を選んで視聴開始する画面）。
class _StreamSelectorLayout extends ConsumerWidget {
  const _StreamSelectorLayout({
    required this.roomId,
    required this.streams,
    required this.participants,
    required this.compact,
  });

  final String roomId;
  final List<VoiceVideoStream> streams;
  final List<VoiceParticipant> participants;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = ref.read(voiceControllerProvider);
    final tileWidth = compact ? 240.0 : 300.0;
    final tileHeight = compact ? 148.0 : 182.0;

    void openFullscreen(VoiceVideoStream stream) {
      controller.setFocusedStream(stream.streamId);
      unawaited(
        openFullscreenVideo(
          context,
          roomId: roomId,
          streamId: stream.streamId,
        ),
      );
    }

    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
            child: Text(
              '配信中 (${streams.length})',
              style: MvText.user.copyWith(color: MvColors.textSoft),
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: SizedBox(
            height: tileHeight,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: streams.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (context, i) {
                final s = streams[i];
                return SizedBox(
                  width: tileWidth,
                  child: VideoStreamTile(
                    key: ValueKey(s.streamId),
                    stream: s,
                    videoBuilder: (_) => buildLivekitVideo(controller, s),
                    onSelect: () => controller.setFocusedStream(s.streamId),
                    onFullscreen: () => openFullscreen(s),
                    onOpenAudioMenu: (pos) => unawaited(
                      openStreamAudioMenu(
                        context,
                        controller,
                        s,
                        pos,
                        onFullscreenChanged: (value) {
                          if (value) openFullscreen(s);
                        },
                      ),
                    ),
                    onToggleAudioMute: s.hasAudio
                        ? () => unawaited(
                            controller.setStreamAudioMuted(
                              s.streamId,
                              !s.isAudioMuted,
                            ),
                          )
                        : null,
                  ),
                );
              },
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 18, 16, 8),
            child: Text(
              '参加者 (${participants.length})',
              style: MvText.user.copyWith(color: MvColors.textSoft),
            ),
          ),
        ),
        SliverLayoutBuilder(
          builder: (context, constraints) {
            final cols = compact
                ? 2
                : (constraints.crossAxisExtent / 220).floor().clamp(2, 5);
            return SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              sliver: SliverGrid(
                delegate: SliverChildBuilderDelegate(
                  (_, i) => ParticipantTile(
                    key: ValueKey(participants[i].key),
                    participant: participants[i],
                    compact: compact,
                  ),
                  childCount: participants.length,
                ),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: cols,
                  mainAxisSpacing: 12,
                  crossAxisSpacing: 12,
                  childAspectRatio: compact ? 1.0 : 1.15,
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

/// 状態 B: 選択中の配信をメインステージで大きく表示し、未選択の他配信を下部に小画面表示する。
class _FocusedStreamLayout extends ConsumerStatefulWidget {
  const _FocusedStreamLayout({
    required this.roomId,
    required this.focused,
    required this.otherStreams,
    required this.participants,
    required this.compact,
  });

  final String roomId;
  final VoiceVideoStream focused;
  final List<VoiceVideoStream> otherStreams;
  final List<VoiceParticipant> participants;
  final bool compact;

  @override
  ConsumerState<_FocusedStreamLayout> createState() =>
      _FocusedStreamLayoutState();
}

class _FocusedStreamLayoutState extends ConsumerState<_FocusedStreamLayout> {
  final _viewportKey = GlobalKey<ZoomableVideoViewportState>();
  double _zoom = kMinVideoZoom;

  @override
  void didUpdateWidget(covariant _FocusedStreamLayout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focused.streamId != widget.focused.streamId) {
      _zoom = kMinVideoZoom;
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = ref.read(voiceControllerProvider);
    final focused = widget.focused;
    final zoomed = _zoom > kMinVideoZoom + 0.01;
    final stripHeight = widget.compact ? 104.0 : 120.0;
    final smallStreamWidth = widget.compact ? 172.0 : 204.0;
    final participantWidth = widget.compact ? 100.0 : 114.0;

    void openFullscreen(VoiceVideoStream stream) {
      controller.setFocusedStream(stream.streamId);
      unawaited(
        openFullscreenVideo(
          context,
          roomId: widget.roomId,
          streamId: stream.streamId,
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(
                borderRadius: MvRadius.brXl,
                border: Border.all(
                  color: MvColors.accent.withValues(alpha: 0.75),
                  width: 1.5,
                ),
              ),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  GestureDetector(
                    onSecondaryTapDown: (d) => unawaited(
                      openStreamAudioMenu(
                        context,
                        controller,
                        focused,
                        d.globalPosition,
                        onFullscreenChanged: (value) {
                          if (value) openFullscreen(focused);
                        },
                      ),
                    ),
                    onLongPressStart: (d) => unawaited(
                      openStreamAudioMenu(
                        context,
                        controller,
                        focused,
                        d.globalPosition,
                        onFullscreenChanged: (value) {
                          if (value) openFullscreen(focused);
                        },
                      ),
                    ),
                    child: ZoomableVideoViewport(
                      key: _viewportKey,
                      streamKey: focused.streamId,
                      onZoomChanged: (z) => setState(() => _zoom = z),
                      onDoubleTap: () => openFullscreen(focused),
                      child: buildLivekitVideo(controller, focused),
                    ),
                  ),
                  // 上部オーバーレイ: 左（種別・配信者名）と右（ズームリセット・配信ミュート・フルスクリーン・閉じる）
                  Positioned(
                    left: 12,
                    right: 12,
                    top: 12,
                    child: Row(
                      children: [
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: IgnorePointer(
                              child: Container(
                                padding: const EdgeInsets.fromLTRB(6, 5, 12, 5),
                                decoration: BoxDecoration(
                                  color: MvColors.background.withValues(
                                    alpha: 0.86,
                                  ),
                                  borderRadius: MvRadius.brPill,
                                  border: Border.all(color: MvColors.border),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 2,
                                      ),
                                      decoration: const BoxDecoration(
                                        color: MvColors.accentSurface,
                                        borderRadius: MvRadius.brPill,
                                      ),
                                      child: Text(
                                        focused.sourceLabel,
                                        style: const TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                          color: MvColors.accentText,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Flexible(
                                      child: Text(
                                        focused.displayName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: MvText.user,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (zoomed) ...[
                          Tooltip(
                            message: 'ズームを等倍にリセット',
                            child: Material(
                              color: MvColors.accentSurface,
                              shape: const StadiumBorder(
                                side: BorderSide(color: MvColors.accentBright),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                onTap: () =>
                                    _viewportKey.currentState?.resetZoom(),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 6,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        '${_zoom.toStringAsFixed(1)}x',
                                        style: MvText.code.copyWith(
                                          color: MvColors.accentText,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      const Icon(
                                        Icons.refresh,
                                        size: 14,
                                        color: MvColors.accentText,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                        if (focused.hasAudio) ...[
                          StreamAudioMuteButton(
                            muted: focused.isAudioMuted,
                            onPressed: () => unawaited(
                              controller.setStreamAudioMuted(
                                focused.streamId,
                                !focused.isAudioMuted,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                        StreamFullscreenButton(
                          onPressed: () => openFullscreen(focused),
                        ),
                        const SizedBox(width: 8),
                        Tooltip(
                          message: '配信の拡大表示を閉じる',
                          child: Material(
                            color: MvColors.background.withValues(alpha: 0.86),
                            shape: const CircleBorder(
                              side: BorderSide(color: MvColors.borderStrong),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              onTap: () => controller.setFocusedStream(null),
                              child: const SizedBox(
                                width: 36,
                                height: 36,
                                child: Icon(
                                  Icons.close,
                                  size: 18,
                                  color: MvColors.text,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  // 左下: ズーム操作ヒント（ズーム中のみ）
                  if (zoomed)
                    Positioned(
                      left: 12,
                      right: 12,
                      bottom: 12,
                      child: Align(
                        alignment: Alignment.bottomLeft,
                        child: IgnorePointer(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: MvColors.background.withValues(alpha: 0.74),
                              borderRadius: MvRadius.brPill,
                            ),
                            child: const Text(
                              'ドラッグで移動 ・ ダブルタップでリセット',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: MvText.dim,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        // 下部ストリップ: 未選択の他配信（小画面）＋参加者コンパクトタイル
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 4),
          child: Text(
            widget.otherStreams.isNotEmpty
                ? 'その他の配信 (${widget.otherStreams.length}) ・ 参加者 (${widget.participants.length})'
                : '参加者 (${widget.participants.length})',
            style: MvText.dim.copyWith(color: MvColors.textSoft),
          ),
        ),
        SizedBox(
          height: stripHeight,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            itemCount: widget.otherStreams.length + widget.participants.length,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, index) {
              if (index < widget.otherStreams.length) {
                final s = widget.otherStreams[index];
                return SizedBox(
                  width: smallStreamWidth,
                  child: VideoStreamTile(
                    key: ValueKey('small:${s.streamId}'),
                    stream: s,
                    compact: true,
                    videoBuilder: (_) => buildLivekitVideo(controller, s),
                    onSelect: () => controller.setFocusedStream(s.streamId),
                    onOpenAudioMenu: (pos) => unawaited(
                      openStreamAudioMenu(
                        context,
                        controller,
                        s,
                        pos,
                        onFullscreenChanged: (value) {
                          if (value) openFullscreen(s);
                        },
                      ),
                    ),
                    onToggleAudioMute: s.hasAudio
                        ? () => unawaited(
                            controller.setStreamAudioMuted(
                              s.streamId,
                              !s.isAudioMuted,
                            ),
                          )
                        : null,
                  ),
                );
              }
              final p =
                  widget.participants[index - widget.otherStreams.length];
              return SizedBox(
                width: participantWidth,
                child: ParticipantTile(
                  key: ValueKey('strip:${p.key}'),
                  participant: p,
                  compact: true,
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _VoiceChatButton extends ConsumerWidget {
  const _VoiceChatButton({required this.room, required this.compact});
  final Room room;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 未読ドットだけリアルタイム更新するため、この小ウィジェット内で syncTick を監視する。
    ref.watch(syncTickProvider);
    final sidePaneOpen =
        !compact && ref.watch(navProvider.select((s) => s.showVoiceChatPane));
    final hasUnread = !sidePaneOpen && unreadOf(room).unread;
    final tooltip = compact
        ? 'この通話ルームのチャット'
        : sidePaneOpen
        ? 'チャットサイドペインを閉じる'
        : 'チャットサイドペインを開く';

    return Stack(
      clipBehavior: Clip.none,
      children: [
        Tooltip(
          message: tooltip,
          child: Material(
            color: sidePaneOpen ? MvColors.accentSurface : MvColors.input,
            shape: CircleBorder(
              side: BorderSide(
                color: sidePaneOpen
                    ? MvColors.accentBright
                    : Colors.transparent,
              ),
            ),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: () {
                final n = ref.read(navProvider.notifier);
                if (compact) {
                  n.setMainView(MainView.chat);
                } else {
                  n.toggleVoiceChatPane();
                }
              },
              child: SizedBox(
                width: 36,
                height: 36,
                child: Icon(
                  Icons.chat_bubble_outline,
                  size: 18,
                  color: sidePaneOpen ? MvColors.accentBright : MvColors.text,
                ),
              ),
            ),
          ),
        ),
        if (hasUnread)
          Positioned(
            right: 1,
            top: 1,
            child: IgnorePointer(
              child: Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: MvColors.danger,
                  shape: BoxShape.circle,
                  border: Border.all(color: MvColors.card, width: 1.5),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _EmptyCall extends StatelessWidget {
  const _EmptyCall({required this.onJoin});
  final VoidCallback onJoin;

  @override
  Widget build(BuildContext context) => Center(
        child: MvCard(
          shadow: false,
          padding: const EdgeInsets.all(28),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.headset_mic_outlined, size: 44, color: MvColors.accentBright),
            const SizedBox(height: 12),
            const Text('まだ誰も通話していません', style: MvText.header),
            const SizedBox(height: 4),
            const Text('参加すると、Element Call / Element X からも同じ通話に入れます。', style: MvText.dim),
            const SizedBox(height: 18),
            FilledButton.icon(onPressed: onJoin, icon: const Icon(Icons.call), label: const Text('通話に参加')),
          ]),
        ),
      );
}

class _Controls extends ConsumerWidget {
  const _Controls({required this.room, required this.call, required this.joined});
  final Room room;
  final VoiceCallState call;
  final bool joined;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = ref.read(voiceControllerProvider);
    if (!joined) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 18, top: 6),
        child: Center(
          child: FilledButton.icon(
            onPressed: call.isActive && call.roomId != room.id
                ? () async {
                    await c.leave();
                    await c.join(room);
                  }
                : () => unawaited(c.join(room)),
            icon: const Icon(Icons.call),
            label: Text(call.isActive ? 'この通話に移動' : '通話に参加'),
          ),
        ),
      );
    }
    final effectiveMuted = call.selfMuted || call.selfDeafened;
    return Padding(
      padding: const EdgeInsets.only(bottom: 18, top: 6),
      child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        MvRoundButton(
          icon: effectiveMuted ? Icons.mic_off : Icons.mic_none,
          tooltip: effectiveMuted ? 'ミュート解除' : 'ミュート',
          active: effectiveMuted,
          size: 48,
          iconSize: 22,
          onPressed: () => unawaited(c.setMuted(!effectiveMuted)),
        ),
        const SizedBox(width: 14),
        MvRoundButton(
          icon: call.selfDeafened ? Icons.headset_off : Icons.headset_outlined,
          tooltip: call.selfDeafened ? 'スピーカーミュート解除' : 'スピーカーミュート',
          active: call.selfDeafened,
          size: 48,
          iconSize: 22,
          onPressed: () => unawaited(c.setDeafened(!call.selfDeafened)),
        ),
        const SizedBox(width: 14),
        MvRoundButton(
          icon: Icons.settings_outlined,
          tooltip: '音声設定',
          size: 48,
          iconSize: 22,
          onPressed: () => unawaited(openVoiceSettings(context)),
        ),
        // ここにビデオ・画面共有のボタンを追加できる（今回は対象外）。
        const SizedBox(width: 14),
        MvRoundButton(
          icon: Icons.call_end,
          tooltip: '切断',
          size: 48,
          iconSize: 22,
          background: MvColors.danger,
          foreground: Colors.white,
          onPressed: () => unawaited(c.leave()),
        ),
      ]),
    );
  }
}

/// 画面上の PTT ボタン（押している間だけ送信）。
class _PttButton extends ConsumerWidget {
  const _PttButton({required this.pressed});
  final bool pressed;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = ref.read(voiceControllerProvider);
    return Listener(
      onPointerDown: (_) => c.setPttPressed(true),
      onPointerUp: (_) => c.setPttPressed(false),
      onPointerCancel: (_) => c.setPttPressed(false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 80),
        height: 56,
        decoration: BoxDecoration(
          gradient: pressed ? null : MvColors.accentGradient,
          color: pressed ? MvColors.accentText : null,
          borderRadius: MvRadius.brPill,
          boxShadow: pressed
              ? const [BoxShadow(color: Color(0x6686B300), blurRadius: 18)]
              : null,
        ),
        alignment: Alignment.center,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.mic, color: MvColors.onAccent),
          const SizedBox(width: 8),
          Text(pressed ? '送信中…' : '長押しで話す (Push-to-Talk)',
              style: const TextStyle(color: MvColors.onAccent, fontWeight: FontWeight.w800, fontSize: 15)),
        ]),
      ),
    );
  }
}
