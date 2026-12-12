// コンポーザの返信先・編集対象（ルーム × スレッドごと）。

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show KeepAliveLink;
import 'package:matrix/matrix.dart';
import 'package:meta/meta.dart';

@immutable
class ComposerTarget {
  const ComposerTarget({this.replyTo, this.editing});
  final Event? replyTo;
  final Event? editing;

  bool get isEmpty => replyTo == null && editing == null;
}

/// キーは `roomId` または `roomId|threadRootId`。
///
/// 返信先・編集対象が設定されている間だけ保持し（別のルームへ移っても残る）、
/// 空になって誰も見ていなければ破棄する。
class ComposerTargetNotifier extends Notifier<ComposerTarget> {
  ComposerTargetNotifier(this.key);
  final String key;
  KeepAliveLink? _keepAlive;

  @override
  ComposerTarget build() {
    _keepAlive = null;
    return const ComposerTarget();
  }

  void reply(Event e) => _set(ComposerTarget(replyTo: e));
  void edit(Event e) => _set(ComposerTarget(editing: e));
  void clear() => _set(const ComposerTarget());

  void _set(ComposerTarget next) {
    if (next.isEmpty) {
      _keepAlive?.close();
      _keepAlive = null;
    } else {
      _keepAlive ??= ref.keepAlive();
    }
    state = next;
  }
}

final composerTargetProvider = NotifierProvider.autoDispose
    .family<ComposerTargetNotifier, ComposerTarget, String>(
        ComposerTargetNotifier.new);

String composerKey(String roomId, [String? threadRootId]) =>
    threadRootId == null ? roomId : '$roomId|$threadRootId';
