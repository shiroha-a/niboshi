// 音声設定のモデルと永続化。

import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/logging.dart';
import 'voice_models.dart';

@immutable
class AudioSettings {
  const AudioSettings({
    this.inputDeviceId,
    this.outputDeviceId,
    this.inputMode = VoiceInputMode.vad,
    this.vadThresholdDb = -42,
    this.pttKey = 'altRight',
    this.noiseSuppressionMode = NoiseSuppressionMode.rnnoise,
    this.inputGainDb = kDefaultMicInputGainDb,
    this.echoCancellation = true,
    this.autoGainControl = true,
    this.joinMuteMode = VoiceJoinMuteMode.speakerMuted,
  });

  /// null はシステムの既定デバイス。
  final String? inputDeviceId;
  final String? outputDeviceId;
  final VoiceInputMode inputMode;

  /// VAD ゲートのしきい値（dBFS）。これを下回る入力は送信しない。
  final double vadThresholdDb;

  /// PTT に割り当てたキー（hotkey_manager の PhysicalKeyboardKey の debugName を
  /// lowerCamelCase にしたもの。例: altRight, keyV）。
  final String pttKey;

  final NoiseSuppressionMode noiseSuppressionMode;

  /// マイク入力ゲイン（-24.0〜+24.0 dB、0.0 dB = 等倍）。Linux カスタムキャプチャで適用。
  final double inputGainDb;

  final bool echoCancellation;
  final bool autoGainControl;

  /// 部屋に入るときの初期ミュート状態。
  final VoiceJoinMuteMode joinMuteMode;

  /// 部屋に入るときにマイクをミュートにするか。
  bool get joinWithMicMuted => joinMuteMode != VoiceJoinMuteMode.none;

  /// 部屋に入るときにスピーカーをミュートにするか。
  bool get joinWithSpeakerMuted =>
      joinMuteMode == VoiceJoinMuteMode.speakerMuted;

  /// 後方互換用: ノイズ抑制（RNNoise）が有効かどうか。
  bool get noiseSuppression =>
      noiseSuppressionMode == NoiseSuppressionMode.rnnoise;

  AudioSettings copyWith({
    String? inputDeviceId,
    bool clearInputDevice = false,
    String? outputDeviceId,
    bool clearOutputDevice = false,
    VoiceInputMode? inputMode,
    double? vadThresholdDb,
    String? pttKey,
    NoiseSuppressionMode? noiseSuppressionMode,
    double? inputGainDb,
    bool? echoCancellation,
    bool? autoGainControl,
    VoiceJoinMuteMode? joinMuteMode,
  }) =>
      AudioSettings(
        inputDeviceId:
            clearInputDevice ? null : (inputDeviceId ?? this.inputDeviceId),
        outputDeviceId:
            clearOutputDevice ? null : (outputDeviceId ?? this.outputDeviceId),
        inputMode: inputMode ?? this.inputMode,
        vadThresholdDb: vadThresholdDb ?? this.vadThresholdDb,
        pttKey: pttKey ?? this.pttKey,
        noiseSuppressionMode: noiseSuppressionMode ?? this.noiseSuppressionMode,
        inputGainDb: inputGainDb != null
            ? clampMicInputGainDb(inputGainDb)
            : this.inputGainDb,
        echoCancellation: echoCancellation ?? this.echoCancellation,
        autoGainControl: autoGainControl ?? this.autoGainControl,
        joinMuteMode: joinMuteMode ?? this.joinMuteMode,
      );

  Map<String, Object?> toJson() => {
        'inputDeviceId': inputDeviceId,
        'outputDeviceId': outputDeviceId,
        'inputMode': inputMode.name,
        'vadThresholdDb': vadThresholdDb,
        'pttKey': pttKey,
        'noiseSuppressionMode': noiseSuppressionMode.name,
        'noiseSuppression': noiseSuppressionMode != NoiseSuppressionMode.off,
        'inputGainDb': inputGainDb,
        'echoCancellation': echoCancellation,
        'autoGainControl': autoGainControl,
        'joinMuteMode': joinMuteMode.name,
      };

  /// 保存済み JSON から復元する。型が合わないフィールドは例外にせず既定値を使う。
  factory AudioSettings.fromJson(Map<String, Object?> json) {
    const d = AudioSettings();
    T? field<T>(String key) {
      final v = json[key];
      if (v == null || v is T) return v as T?;
      log('voice').fine('音声設定の $key の型が不正なため既定値を使います: ${v.runtimeType}');
      return null;
    }

    final modeName = field<String>('noiseSuppressionMode');
    final NoiseSuppressionMode nsMode;
    if (modeName != null) {
      nsMode = modeName == NoiseSuppressionMode.off.name
          ? NoiseSuppressionMode.off
          : NoiseSuppressionMode.rnnoise;
    } else if (field<bool>('noiseSuppression') case final enabled?) {
      nsMode = enabled
          ? NoiseSuppressionMode.rnnoise
          : NoiseSuppressionMode.off;
    } else {
      nsMode = d.noiseSuppressionMode;
    }
    return AudioSettings(
      inputDeviceId: field<String>('inputDeviceId'),
      outputDeviceId: field<String>('outputDeviceId'),
      inputMode: VoiceInputMode.values.firstWhere(
        (m) => m.name == json['inputMode'],
        orElse: () => d.inputMode,
      ),
      vadThresholdDb:
          field<num>('vadThresholdDb')?.toDouble() ?? d.vadThresholdDb,
      pttKey: field<String>('pttKey') ?? d.pttKey,
      noiseSuppressionMode: nsMode,
      inputGainDb: clampMicInputGainDb(
        field<num>('inputGainDb')?.toDouble() ?? d.inputGainDb,
      ),
      echoCancellation: field<bool>('echoCancellation') ?? d.echoCancellation,
      autoGainControl: field<bool>('autoGainControl') ?? d.autoGainControl,
      joinMuteMode: VoiceJoinMuteMode.values.firstWhere(
        (m) => m.name == json['joinMuteMode'],
        orElse: () => d.joinMuteMode,
      ),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AudioSettings &&
      jsonEncode(other.toJson()) == jsonEncode(toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

/// [AudioSettings] を shared_preferences に保存する。
class AudioSettingsStore {
  static const _key = 'audio_settings.v1';

  Future<AudioSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return const AudioSettings();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        log('voice').warning('保存された音声設定が JSON オブジェクトではないため既定値を使います');
        return const AudioSettings();
      }
      return AudioSettings.fromJson(decoded.cast<String, Object?>());
    } on FormatException catch (e) {
      log('voice').warning('保存された音声設定の JSON が壊れているため既定値を使います', e);
      return const AudioSettings();
    }
  }

  Future<void> save(AudioSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode(settings.toJson()));
  }
}
