// 入力感度（VAD）ゲート。
//
// 入力レベル（dBFS）がしきい値以上になったらすぐに開き、しきい値を下回った状態が
// [VadGate.hangoverMs]（既定 300ms）続いたら閉じる（ヒステリシス）。
// 語尾や息継ぎで音声が途切れないようにするため。
//
// 純粋なクラス。時刻はサンプルと一緒に渡す。

import 'dart:math' as math;
import 'dart:typed_data';

class VadGate {
  VadGate({required this.thresholdDb, this.hangoverMs = 300});

  /// 開くしきい値（dBFS）。
  double thresholdDb;

  /// しきい値を下回ってから閉じるまでの時間。
  final int hangoverMs;

  bool _open = false;
  int? _belowSinceMs;

  bool get isOpen => _open;

  /// サンプルを 1 つ与える。ゲートの状態が変わったら true を返す。
  ///
  /// [timestampMs] は単調増加していること。
  bool feed(double levelDb, int timestampMs) {
    final wasOpen = _open;
    if (levelDb >= thresholdDb) {
      _open = true;
      _belowSinceMs = null;
    } else if (_open) {
      final since = _belowSinceMs ??= timestampMs;
      if (timestampMs - since >= hangoverMs) {
        _open = false;
        _belowSinceMs = null;
      }
    }
    return wasOpen != _open;
  }

  /// サンプルが途切れたとき（デバイス切り替えなど）に呼ぶ。閉じた状態に戻す。
  void reset() {
    _open = false;
    _belowSinceMs = null;
  }
}

/// 入力レベルのフレームがこれ以上届かなければ、メーターが止まったとみなす（ms）。
const int kMeterStallTimeoutMs = 1500;

/// 一度届いた入力レベルのフレームが [timeoutMs] 以上途絶えているか。
/// まだ 1 つも届いていなければ（[lastFrameMs] が null）false。
bool meterStalled({
  required int? lastFrameMs,
  required int nowMs,
  int timeoutMs = kMeterStallTimeoutMs,
}) =>
    lastFrameMs != null && nowMs - lastFrameMs >= timeoutMs;

/// 無音として扱う下限（dBFS）。
const double kSilenceDb = -100;

/// 16bit リトルエンディアン PCM の RMS を dBFS で返す。
double pcm16RmsDb(Uint8List bytes) {
  final n = bytes.lengthInBytes ~/ 2;
  if (n == 0) return kSilenceDb;
  final data = ByteData.sublistView(bytes);
  var sum = 0.0;
  for (var i = 0; i < n; i++) {
    final s = data.getInt16(i * 2, Endian.little) / 32768.0;
    sum += s * s;
  }
  return amplitudeToDb(math.sqrt(sum / n));
}

/// 32bit float リトルエンディアン PCM の RMS を dBFS で返す。
double float32RmsDb(Uint8List bytes) {
  final n = bytes.lengthInBytes ~/ 4;
  if (n == 0) return kSilenceDb;
  final data = ByteData.sublistView(bytes);
  var sum = 0.0;
  for (var i = 0; i < n; i++) {
    final s = data.getFloat32(i * 4, Endian.little);
    sum += s * s;
  }
  return amplitudeToDb(math.sqrt(sum / n));
}

/// 振幅（0.0〜1.0）を dBFS に変換する。
double amplitudeToDb(double amplitude) {
  if (amplitude <= 0) return kSilenceDb;
  final db = 20 * math.log(amplitude) / math.ln10;
  return db < kSilenceDb ? kSilenceDb : db;
}
