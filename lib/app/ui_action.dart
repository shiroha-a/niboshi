// UI から起こした非同期操作の失敗をユーザーに知らせる。

import 'package:material_ui/material_ui.dart';

import '../core/logging.dart';

/// [action] を実行し、失敗したらログに残して [errorMessage] をスナックバーで表示する。
/// 例外は外へ投げないので、`unawaited(runUiAction(...))` のように呼んでよい。
///
/// ボトムシートやダイアログを閉じた直後に呼ばれても表示できるよう、
/// [ScaffoldMessenger] は呼び出し時点で取得しておき、失敗時にまだマウントされていれば表示する。
Future<void> runUiAction(
  BuildContext context,
  Future<void> Function() action, {
  required String errorMessage,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    await action();
  } catch (e, s) {
    log('ui').warning(errorMessage, e, s);
    if (messenger != null && messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(errorMessage)));
    }
  }
}
