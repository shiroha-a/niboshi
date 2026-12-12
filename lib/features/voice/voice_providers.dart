// UI から音声機能を使うための Riverpod プロバイダー。
//
// UI はこのファイルと voice_models.dart だけに依存する。
// 中身は VoiceController（voice_controller.dart）への薄いアダプター。

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:matrix/matrix.dart';

import '../../core/client_manager.dart';
import 'audio_settings.dart';
import 'ptt_service.dart';
import 'voice_controller.dart';
import 'voice_models.dart';

/// アプリ全体で 1 つの VoiceController。
final voiceControllerProvider = Provider<VoiceController>((ref) {
  final client = ref.watch(clientProvider);
  final controller = VoiceController(client);
  // 保存済みの配信音声設定（音量・ローカルミュート）を復元する。
  // 復元が参加より後に完了しても、購読済みトラックには再適用される。
  unawaited(controller.restoreStreamAudioPreferences());
  ref.onDispose(() => unawaited(controller.dispose()));
  return controller;
});

/// 自分の通話の状態。
final voiceCallStateProvider = StreamProvider<VoiceCallState>((ref) async* {
  final c = ref.watch(voiceControllerProvider);
  yield c.state;
  yield* c.stateStream;
});

/// あるルームの通話参加者（自分が参加していなくても分かる）。
/// 自分が参加中のルームは LiveKit の情報（発話中・ミュート）で補完される。
/// 誰も見なくなったら購読を解除する。
final roomVoiceParticipantsProvider =
    StreamProvider.autoDispose.family<List<VoiceParticipant>, String>((ref, roomId) async* {
  final c = ref.watch(voiceControllerProvider);
  final client = ref.watch(clientProvider);
  List<VoiceParticipant> current() {
    final room = client.getRoomById(RoomId(roomId));
    if (room == null) return const [];
    final state = c.state;
    if (state.roomId == roomId && state.isActive) return state.participants;
    return c.roomParticipants(room);
  }

  yield current();
  final merged = StreamController<void>();
  final subs = [
    c.roomParticipantsChanged.listen((_) => merged.add(null)),
    c.stateStream.listen((_) => merged.add(null)),
  ];
  ref.onDispose(() {
    for (final s in subs) {
      unawaited(s.cancel());
    }
    unawaited(merged.close());
  });
  await for (final _ in merged.stream) {
    yield current();
  }
});

/// 音声設定（保存済みの値を読み込み、変更すると保存して VoiceController に反映する）。
class AudioSettingsNotifier extends AsyncNotifier<AudioSettings> {
  final _store = AudioSettingsStore();

  @override
  Future<AudioSettings> build() async {
    final s = await _store.load();
    await ref.read(voiceControllerProvider).updateSettings(s);
    return s;
  }

  Future<void> change(
    AudioSettings Function(AudioSettings) change, {
    bool persist = true,
  }) async {
    final next = change(state.value ?? const AudioSettings());
    state = AsyncData(next);
    if (persist) {
      await _store.save(next);
    }
    await ref.read(voiceControllerProvider).updateSettings(next);
  }
}

final audioSettingsProvider =
    AsyncNotifierProvider<AudioSettingsNotifier, AudioSettings>(AudioSettingsNotifier.new);

/// PTT のキー割り当て。音声設定が変わるたびに登録し直す。
/// アプリのルートで watch しておく（voiceRuntimeProvider）。
final pttServiceProvider = Provider<PttService>((ref) {
  final service = PttService(ref.watch(voiceControllerProvider));
  ref.onDispose(() => unawaited(service.dispose()));
  return service;
});

/// 音声まわりの常駐処理（設定の読み込み・VoiceController への反映と PTT の登録）。
final voiceRuntimeProvider = Provider<void>((ref) {
  final voice = ref.watch(voiceControllerProvider);
  final service = ref.watch(pttServiceProvider);
  final settings = ref.watch(audioSettingsProvider).value;
  if (settings == null) return;
  if (voice.settings != settings) {
    unawaited(voice.updateSettings(settings));
  }
  unawaited(service.configure(
    keyName: settings.pttKey,
    enabled: settings.inputMode == VoiceInputMode.pushToTalk,
  ));
});
