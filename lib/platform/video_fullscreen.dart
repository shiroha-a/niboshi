// 動画配信のフルスクリーン表示で OS 側のウィンドウ／システム UI を切り替える。
//
// - デスクトップ（Linux / Windows）: OS ウィンドウを真のフルスクリーンにする。
//   Flutter の最大化ではなく [Window.isFullScreen] を使い、入る前の状態を保存して
//   自分が変更したときだけ終了時に戻す。
// - Android: システム UI を隠す immersiveSticky にし、終了時に edgeToEdge へ戻す。
// - それ以外（iOS・Web など）は何もしない。
//
// 呼び出し側は返り値の [VideoFullscreenSession.restore] を必ず finally で呼ぶこと。

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../core/logging.dart';

final _log = log('video_fullscreen');

/// フルスクリーン表示を終了し、入る前のウィンドウ／システム UI 状態へ戻すセッション。
abstract class VideoFullscreenSession {
  const VideoFullscreenSession();

  Future<void> restore();
}

class _NoopVideoFullscreenSession extends VideoFullscreenSession {
  const _NoopVideoFullscreenSession();

  @override
  Future<void> restore() async {}
}

class _DesktopVideoFullscreenSession extends VideoFullscreenSession {
  _DesktopVideoFullscreenSession(this._window, this._changed);

  final Window _window;

  /// このセッションがフルスクリーンへ変更したか（元からフルスクリーンなら false）。
  final bool _changed;

  @override
  Future<void> restore() async {
    if (!_changed) return;
    try {
      _window.isFullScreen = false;
    } on Object catch (e, s) {
      _log.warning('ウィンドウのフルスクリーン解除に失敗', e, s);
    }
  }
}

class _AndroidVideoFullscreenSession extends VideoFullscreenSession {
  const _AndroidVideoFullscreenSession();

  @override
  Future<void> restore() async {
    try {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    } on Object catch (e, s) {
      _log.warning('システム UI の復帰に失敗', e, s);
    }
  }
}

/// 動画配信のフルスクリーン表示に入り、終了用のセッションを返す。
Future<VideoFullscreenSession> enterVideoFullscreen() async {
  if (!kIsWeb && (Platform.isLinux || Platform.isWindows)) {
    try {
      final window = WindowManager.instance.getCurrent();
      if (window != null) {
        final wasFullScreen = window.isFullScreen;
        if (wasFullScreen) return _DesktopVideoFullscreenSession(window, false);
        window.isFullScreen = true;
        return _DesktopVideoFullscreenSession(window, true);
      }
    } on Object catch (e, s) {
      _log.warning('ウィンドウのフルスクリーン化に失敗', e, s);
    }
    return const _NoopVideoFullscreenSession();
  }
  if (!kIsWeb && Platform.isAndroid) {
    try {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      return const _AndroidVideoFullscreenSession();
    } on Object catch (e, s) {
      _log.warning('システム UI の非表示に失敗', e, s);
    }
  }
  return const _NoopVideoFullscreenSession();
}