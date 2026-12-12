// ビデオ配信の表示と右クリックメニューを、通常表示とフルスクリーン表示で共用する。

import 'dart:async';

import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../voice_controller.dart';
import '../voice_models.dart';
import 'video_stream_tile.dart';

/// 配信の LiveKit 映像トラックを描画する。トラック未到着ならプレースホルダー。
Widget buildLivekitVideo(VoiceController controller, VoiceVideoStream stream) {
  final track = controller.videoTrackFor(stream.streamId);
  if (track == null) {
    return const Center(
      child: Icon(Icons.videocam_off_outlined, size: 32, color: MvColors.textDim),
    );
  }
  return lk.VideoTrackRenderer(
    track,
    key: ValueKey('${stream.streamId}:${track.sid ?? track.hashCode}'),
    fit: lk.VideoViewFit.contain,
    mirrorMode: lk.VideoViewMirrorMode.off,
  );
}

/// 配信音量・ミュート・フルスクリーンを調整するポップオーバーを開く。
///
/// フルスクリーン表示中に開いたメニューでは [isFullscreen] を true にして
/// チェック済みで表示し、チェックを外すと [onFullscreenChanged] に false が届く。
Future<void> openStreamAudioMenu(
  BuildContext context,
  VoiceController controller,
  VoiceVideoStream stream,
  Offset position, {
  bool isFullscreen = false,
  ValueChanged<bool>? onFullscreenChanged,
}) => showStreamAudioVolumePopover(
  context,
  stream: stream,
  position: position,
  onVolumeChanged: (v) =>
      unawaited(controller.setStreamAudioVolume(stream.streamId, v)),
  onMuteChanged: (m) =>
      unawaited(controller.setStreamAudioMuted(stream.streamId, m)),
  isFullscreen: isFullscreen,
  onFullscreenChanged: onFullscreenChanged,
);