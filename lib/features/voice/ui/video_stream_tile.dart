// ビデオ配信（画面共有・カメラ）のサムネイル／小画面カードとオーバーレイ操作ボタン。
// 右クリック（モバイルは長押し）で配信音声の音量・ミュート・フルスクリーンの
// ポップオーバーを開く。一覧カードのタップは拡大表示への選択に使う。

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../voice_models.dart';

/// 未選択配信の一覧カード／小画面ストリップ用タイル。
class VideoStreamTile extends StatelessWidget {
  const VideoStreamTile({
    super.key,
    required this.stream,
    required this.videoBuilder,
    required this.onSelect,
    this.onToggleAudioMute,
    this.onOpenAudioMenu,
    this.onFullscreen,
    this.compact = false,
  });

  final VoiceVideoStream stream;
  final WidgetBuilder videoBuilder;
  final VoidCallback onSelect;
  final VoidCallback? onToggleAudioMute;
  final ValueChanged<Offset>? onOpenAudioMenu;

  /// 右上のフルスクリーンボタンを押したときの動作。null ならボタンを出さない。
  final VoidCallback? onFullscreen;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final radius = compact ? MvRadius.brLg : MvRadius.brXl;
    final card = Material(
      color: MvColors.background,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: const BorderSide(color: MvColors.borderStrong, width: 1.2),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onSelect,
        child: Stack(
          fit: StackFit.expand,
          children: [
            videoBuilder(context),
            // 左上: 配信種別バッジ
            Positioned(
              left: 8,
              top: 8,
              child: Container(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 8 : 10,
                  vertical: compact ? 2 : 3,
                ),
                decoration: BoxDecoration(
                  color: MvColors.background.withValues(alpha: 0.84),
                  borderRadius: MvRadius.brPill,
                ),
                child: Text(
                  stream.sourceLabel,
                  style: TextStyle(
                    fontSize: compact ? 10 : 11,
                    fontWeight: FontWeight.w700,
                    color: MvColors.accentText,
                  ),
                ),
              ),
            ),
            // 右上: 配信音声ミュート・フルスクリーン（音声なしでもフルスクリーンは出す）
            if ((stream.hasAudio && onToggleAudioMute != null) ||
                onFullscreen != null)
              Positioned(
                right: 8,
                top: 8,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (stream.hasAudio && onToggleAudioMute != null)
                      StreamAudioMuteButton(
                        muted: stream.isAudioMuted,
                        compact: compact,
                        onPressed: onToggleAudioMute!,
                      ),
                    if (onFullscreen != null) ...[
                      if (stream.hasAudio && onToggleAudioMute != null)
                        const SizedBox(width: 6),
                      StreamFullscreenButton(
                        compact: compact,
                        onPressed: onFullscreen!,
                      ),
                    ],
                  ],
                ),
              ),
            // 下部: 配信者名
            Positioned(
              left: 8,
              right: 8,
              bottom: 8,
              child: Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: compact ? 8 : 10,
                    vertical: compact ? 2 : 4,
                  ),
                  decoration: BoxDecoration(
                    color: MvColors.background.withValues(alpha: 0.86),
                    borderRadius: MvRadius.brPill,
                  ),
                  child: Text(
                    stream.displayName,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: compact ? 11 : 12,
                      fontWeight: FontWeight.w700,
                      color: MvColors.text,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    if (onOpenAudioMenu == null) return card;
    return GestureDetector(
      onSecondaryTapDown: (d) => onOpenAudioMenu!(d.globalPosition),
      onLongPressStart: (d) => onOpenAudioMenu!(d.globalPosition),
      child: card,
    );
  }
}

/// 配信音声のみをローカルミュート／解除する丸ボタン。
class StreamAudioMuteButton extends StatelessWidget {
  const StreamAudioMuteButton({
    super.key,
    required this.muted,
    required this.onPressed,
    this.compact = false,
  });

  final bool muted;
  final VoidCallback onPressed;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final size = compact ? 32.0 : 36.0;
    final label = muted ? '配信音声のミュートを解除' : 'この配信の音声だけミュート';
    return Semantics(
      button: true,
      toggled: muted,
      label: label,
      child: Tooltip(
        message: label,
        child: Material(
          color: muted
              ? MvColors.dangerSurface
              : MvColors.background.withValues(alpha: 0.84),
          shape: CircleBorder(
            side: BorderSide(
              color: muted ? MvColors.danger : MvColors.borderStrong,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            child: SizedBox(
              width: size,
              height: size,
              child: Icon(
                muted ? Icons.volume_off : Icons.volume_up,
                size: compact ? 16 : 18,
                color: muted ? MvColors.danger : MvColors.text,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 配信をフルスクリーンで表示する丸ボタン。
///
/// フルスクリーン表示中は [fullscreen] を true にして終了アイコンを出す。
class StreamFullscreenButton extends StatelessWidget {
  const StreamFullscreenButton({
    super.key,
    required this.onPressed,
    this.fullscreen = false,
    this.compact = false,
  });

  final VoidCallback onPressed;
  final bool fullscreen;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final size = compact ? 32.0 : 36.0;
    final label = fullscreen ? 'フルスクリーンを終了' : 'フルスクリーンで表示';
    return Semantics(
      button: true,
      toggled: fullscreen,
      label: label,
      child: Tooltip(
        message: label,
        child: Material(
          color: MvColors.background.withValues(alpha: 0.84),
          shape: const CircleBorder(
            side: BorderSide(color: MvColors.borderStrong),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onPressed,
            child: SizedBox(
              width: size,
              height: size,
              child: Icon(
                fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
                size: compact ? 16 : 18,
                color: MvColors.text,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 配信音声の音量（0〜200%）とローカルミュートを調整するポップオーバーを表示する。
///
/// [isFullscreen] はポップオーバーを開いた時点でフルスクリーン表示中かどうか。
/// チェックを変更するとダイアログを閉じ、次のフレームで [onFullscreenChanged] を
/// 呼ぶ（フルスクリーンのルートを二重に pop しないため）。
Future<void> showStreamAudioVolumePopover(
  BuildContext context, {
  required VoiceVideoStream stream,
  required Offset position,
  required ValueChanged<double> onVolumeChanged,
  required ValueChanged<bool> onMuteChanged,
  bool isFullscreen = false,
  ValueChanged<bool>? onFullscreenChanged,
}) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.transparent,
    builder: (context) {
      final size = MediaQuery.sizeOf(context);
      return Stack(
        children: [
          Positioned(
            left: position.dx.clamp(8.0, math.max(8.0, size.width - 276)),
            // 音量スライダー＋ミュート＋フルスクリーンのチェックボックスが収まる高さ。
            top: position.dy.clamp(8.0, math.max(8.0, size.height - 250)),
            child: Material(
              color: Colors.transparent,
              child: _StreamVolumePopover(
                stream: stream,
                onVolumeChanged: onVolumeChanged,
                onMuteChanged: onMuteChanged,
                isFullscreen: isFullscreen,
                onFullscreenChanged: onFullscreenChanged,
              ),
            ),
          ),
        ],
      );
    },
  );
}

class _StreamVolumePopover extends StatefulWidget {
  const _StreamVolumePopover({
    required this.stream,
    required this.onVolumeChanged,
    required this.onMuteChanged,
    required this.isFullscreen,
    required this.onFullscreenChanged,
  });

  final VoiceVideoStream stream;
  final ValueChanged<double> onVolumeChanged;
  final ValueChanged<bool> onMuteChanged;
  final bool isFullscreen;
  final ValueChanged<bool>? onFullscreenChanged;

  @override
  State<_StreamVolumePopover> createState() => _StreamVolumePopoverState();
}

class _StreamVolumePopoverState extends State<_StreamVolumePopover> {
  late double _volume = clampParticipantVolume(widget.stream.audioVolume);
  late bool _muted = widget.stream.isAudioMuted;

  void _setVolume(double v) {
    final rounded = clampParticipantVolume((v * 100).round() / 100);
    setState(() => _volume = rounded);
    widget.onVolumeChanged(rounded);
  }

  @override
  Widget build(BuildContext context) {
    final boosted = !_muted && _volume > kDefaultParticipantVolume;
    return Container(
      width: 268,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: MvColors.cardRaised,
        borderRadius: MvRadius.brLg,
        border: Border.all(color: MvColors.accent.withValues(alpha: 0.6)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 18,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${widget.stream.displayName} — 配信音量',
                    overflow: TextOverflow.ellipsis,
                    style: MvText.user,
                  ),
                ),
                if (widget.stream.hasAudio)
                  Text(
                    '${(_volume * 100).round()}%',
                    style: boosted
                        ? MvText.code.copyWith(color: MvColors.warning)
                        : MvText.code,
                  ),
              ],
            ),
            if (!widget.stream.hasAudio) ...[
              const SizedBox(height: 8),
              const Text(
                'この配信には独立した音声トラックがありません（マイク音声は参加者タイルから調整できます）。',
                style: MvText.dim,
              ),
            ] else ...[
              Slider(
                min: kMinParticipantVolume,
                max: kMaxParticipantVolume,
                value: _volume,
                activeColor: boosted ? MvColors.warning : null,
                onChanged: _muted ? null : _setVolume,
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text('0%', style: MvText.handle),
                    InkWell(
                      borderRadius: MvRadius.brSm,
                      onTap: _muted
                          ? null
                          : () => _setVolume(kDefaultParticipantVolume),
                      child: Tooltip(
                        message: '100% にリセット',
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          child: Text(
                            '100%',
                            style: _muted
                                ? MvText.handle
                                : MvText.handle.copyWith(
                                    color: MvColors.textMuted,
                                  ),
                          ),
                        ),
                      ),
                    ),
                    Text('200%', style: MvText.handle),
                  ],
                ),
              ),
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _muted,
                onChanged: (v) {
                  final next = v ?? false;
                  setState(() => _muted = next);
                  widget.onMuteChanged(next);
                },
                title: const Text(
                  'この配信の音声だけミュート',
                  style: TextStyle(fontSize: 12.5),
                ),
              ),
            ],
            if (widget.onFullscreenChanged != null)
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: widget.isFullscreen,
                onChanged: (v) {
                  final next = v ?? false;
                  final callback = widget.onFullscreenChanged;
                  // このダイアログだけを閉じ、フルスクリーン側の pop と競合させない。
                  Navigator.of(context).pop();
                  WidgetsBinding.instance.addPostFrameCallback(
                    (_) => callback?.call(next),
                  );
                },
                title: const Text(
                  'フルスクリーン',
                  style: TextStyle(fontSize: 12.5),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
