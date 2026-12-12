// 自分の通話メンバーシップ（state event）の送信・更新・退出。
//
// 移植元（Apache-2.0）: matrix-js-sdk src/matrixrtc/MembershipManager.ts
// js-sdk はアクションスケジューラ（MembershipManagerActionScheduler.ts）で
// 状態遷移を管理しているが、ここでは同じ遷移を async/await とタイマーで書いている。
//
//   参加: [SendDelayedEvent] → SendJoinEvent → (UpdateExpiry ループ) + [RestartDelayedEvent ループ]
//   退出: [SendScheduledDelayedLeaveEvent] → 失敗/未使用なら SendLeaveEvent（content は `{}`）
//   （[] は delayed events（MSC4140）が使えるときだけ）
//
// js-sdk と同じ挙動:
// - `expires` は `expiryMs * 更新回数` に伸ばし、`created_ts` は最初の参加時刻のまま。
//   次の更新は `startTime + expiryMs * 回数 - headroom`（ここでは headroom = expiryMs の 20%、
//   つまり各期間の 80% 経過時点。js-sdk の既定 headroom は 5 秒）。
// - M_LIMIT_EXCEEDED は `retry_after_ms`（無ければ 5 秒）後にやり直す。最大 10 回。
// - 5xx・ネットワークエラーは 3 秒後にやり直す。最大 10 回。
// - delayed leave event の送信に失敗したら delayed events なしで参加を続ける。
// - 他の誰か（別デバイス・管理者）に自分のメンバーシップを消されたら参加し直す。
//
// 時刻とタイマーは差し替えられる（[nowMs] と dart:async の Timer。fake_async で制御できる）。
//
// Flutter に依存しない純粋な Dart。

import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:matrix/matrix_api_lite.dart' show MatrixException;

import 'call_membership.dart';

/// メンバーシップの送信に使う API。本番は matrix_rtc_api.dart の実装を使う。
abstract class RtcMembershipApi {
  Future<void> sendStateEvent(
    String roomId,
    String eventType,
    String stateKey,
    Map<String, Object?> content,
  );

  /// MSC4140 の delayed state event。戻り値は delay_id。
  Future<String> sendDelayedStateEvent(
    String roomId,
    String eventType,
    String stateKey,
    Map<String, Object?> content, {
    required int delayMs,
  });

  Future<void> restartDelayedEvent(String delayId);
  Future<void> sendDelayedEventNow(String delayId);
  Future<void> cancelDelayedEvent(String delayId);
}

enum RtcMembershipStatus {
  disconnected,
  connecting,
  connected,
  disconnecting,
  failed,
}

class RtcMembershipConfig {
  const RtcMembershipConfig({
    this.membershipExpiryMs = 10 * 60 * 1000,
    this.refreshFraction = 0.8,
    this.useDelayedEvents = false,
    this.delayedLeaveEventDelayMs = 8000,
    this.delayedLeaveEventRestartMs = 5000,
    this.maximumRateLimitRetryCount = 10,
    this.maximumNetworkErrorRetryCount = 10,
    this.networkErrorRetryMs = 3000,
    this.defaultRateLimitRetryMs = 5000,
    this.ownMembershipMissingGraceMs = 10000,
    this.callIntent = 'audio',
  });

  /// `expires` の 1 期間（ミリ秒）。delayed events がない matrix.org では
  /// 異常終了時の「幽霊参加者」を早く消すために短くする（計画どおり 10 分）。
  final int membershipExpiryMs;

  /// 各期間のどこで更新するか（0.8 = 80% 経過時点）。
  final double refreshFraction;

  /// delayed events（MSC4140）で退出を予約するか。サーバーが対応しているときだけ true にする。
  final bool useDelayedEvents;
  final int delayedLeaveEventDelayMs;
  final int delayedLeaveEventRestartMs;
  final int maximumRateLimitRetryCount;
  final int maximumNetworkErrorRetryCount;
  final int networkErrorRetryMs;
  final int defaultRateLimitRetryMs;

  /// 送信直後は sync にまだ自分のイベントが届いていないので、この時間は
  /// 「自分のメンバーシップが無い」ことを無視する。
  final int ownMembershipMissingGraceMs;

  /// `m.call.intent`。
  final String? callIntent;

  int get headroomMs => (membershipExpiryMs * (1 - refreshFraction)).round();

  RtcMembershipConfig copyWith({bool? useDelayedEvents}) => RtcMembershipConfig(
    membershipExpiryMs: membershipExpiryMs,
    refreshFraction: refreshFraction,
    useDelayedEvents: useDelayedEvents ?? this.useDelayedEvents,
    delayedLeaveEventDelayMs: delayedLeaveEventDelayMs,
    delayedLeaveEventRestartMs: delayedLeaveEventRestartMs,
    maximumRateLimitRetryCount: maximumRateLimitRetryCount,
    maximumNetworkErrorRetryCount: maximumNetworkErrorRetryCount,
    networkErrorRetryMs: networkErrorRetryMs,
    defaultRateLimitRetryMs: defaultRateLimitRetryMs,
    ownMembershipMissingGraceMs: ownMembershipMissingGraceMs,
    callIntent: callIntent,
  );
}

/// エラーの分類（リトライするかどうかの判定）。
enum RtcErrorKind { rateLimited, network, notFound, fatal }

/// js-sdk の actionUpdateFromRateLimitError / actionUpdateFromNetworkErrorRetry /
/// isNotFoundError に相当する判定。
RtcErrorKind classifyRtcError(Object error) {
  if (error is MatrixException) {
    final status = error.response?.statusCode;
    if (error.errcode == 'M_LIMIT_EXCEEDED' || status == 429) {
      return RtcErrorKind.rateLimited;
    }
    if (error.errcode == 'M_NOT_FOUND' || status == 404) {
      return RtcErrorKind.notFound;
    }
    if (status != null && status >= 500 && status < 600) {
      return RtcErrorKind.network;
    }
    return RtcErrorKind.fatal;
  }
  if (error is TimeoutException || error is http.ClientException) {
    return RtcErrorKind.network;
  }
  // dart:io に依存しないよう型名で判定する（SocketException / HttpException など）。
  final name = error.runtimeType.toString();
  if (name.contains('SocketException') ||
      name.contains('HttpException') ||
      name.contains('HandshakeException')) {
    return RtcErrorKind.network;
  }
  // matrix SDK は errcode の無い 5xx を `Exception('http error response')` にする。
  if (error.toString().contains('http error response')) {
    return RtcErrorKind.network;
  }
  return RtcErrorKind.fatal;
}

int? _retryAfterMs(Object error) =>
    error is MatrixException ? error.retryAfterMs : null;

class _Cancelled implements Exception {
  const _Cancelled();
}

class RtcMembershipException implements Exception {
  RtcMembershipException(this.message, [this.cause]);
  final String message;
  final Object? cause;
  @override
  String toString() =>
      'RtcMembershipException: $message${cause != null ? ' ($cause)' : ''}';
}

class RtcMembershipManager {
  RtcMembershipManager({
    required this.api,
    required this.roomId,
    required this.userId,
    required this.deviceId,
    required List<RtcTransport> transports,
    String? roomVersion,
    this.config = const RtcMembershipConfig(),
    int Function()? nowMs,
  }) : _transports = List.unmodifiable(transports),
       _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
       stateKey = buildCallMemberStateKey(
         userId: userId,
         deviceId: deviceId,
         roomVersion: roomVersion,
       );

  final RtcMembershipApi api;
  final String roomId;
  final String userId;
  final String deviceId;
  final RtcMembershipConfig config;
  final String stateKey;
  final List<RtcTransport> _transports;
  final int Function() _nowMs;

  final _statusController = StreamController<RtcMembershipStatus>.broadcast();
  final _errorController = StreamController<Object>.broadcast();

  RtcMembershipStatus _status = RtcMembershipStatus.disconnected;
  RtcMembershipStatus get status => _status;
  Stream<RtcMembershipStatus> get statusStream => _statusController.stream;

  /// 回復できなかったエラー（リトライ上限超過など）。
  Stream<Object> get errors => _errorController.stream;

  bool _active = false;

  /// 参加中（参加しようとしている）か。
  bool get isActive => _active;

  bool _hasMemberEvent = false;

  /// サーバー上に自分のメンバーシップがある（はず）か。
  bool get hasMemberEvent => _hasMemberEvent;

  String? _delayId;
  String? get delayId => _delayId;

  bool _delayedEventsUsable = false;

  int _generation = 0;

  /// 参加し直すたびに増やす。参加し直しは [_generation] を変えないので、
  /// それより前に始まった更新（レート制限で待機中など）が、参加し直した後に
  /// 古い `created_ts`・`expires` を送ったり状態を書き換えたりしないよう、これで見分ける。
  int _joinEpoch = 0;
  int _startTime = 0;
  int _iterations = 1;
  int? _ownCreatedTs;
  int _lastSentTs = 0;
  int? _expectedDelayedLeaveTs;
  int? _nextRefreshAt;
  bool _rejoining = false;

  /// 次に `expires` を更新する時刻（テスト・デバッグ用）。
  int? get nextRefreshAtMs => _nextRefreshAt;

  /// `expires` を何期間分にしているか。
  int get expireUpdateIterations => _iterations;

  Timer? _refreshTimer;
  Timer? _restartTimer;
  final Set<_Sleep> _sleeps = {};

  /// API 呼び出しを直列化する（退出が参加の送信を追い越さないように）。
  Future<void> _chain = Future.value();

  Future<T> _serial<T>(Future<T> Function() op) {
    final completer = Completer<T>();
    _chain = _chain.then((_) async {
      try {
        completer.complete(await op());
      } on Object catch (e, s) {
        completer.completeError(e, s);
      }
    });
    return completer.future;
  }

  void _setStatus(RtcMembershipStatus s) {
    if (_status == s) return;
    _status = s;
    if (!_statusController.isClosed) _statusController.add(s);
  }

  /// 参加する。最初のメンバーシップの送信が成功したら完了する。
  /// 回復できないエラーなら例外を投げ、状態は [RtcMembershipStatus.failed] になる。
  Future<void> join() async {
    if (_active) return;
    _active = true;
    final gen = ++_generation;
    _joinEpoch++;
    _iterations = 1;
    _ownCreatedTs = null;
    _delayedEventsUsable = config.useDelayedEvents;
    _setStatus(RtcMembershipStatus.connecting);
    try {
      await _joinFromScratch(gen);
    } on _Cancelled {
      return;
    } on Object catch (e) {
      _fail(gen, e);
      rethrow;
    }
  }

  Future<void> _joinFromScratch(int gen) async {
    if (_delayedEventsUsable) await _sendDelayedLeave(gen);
    await _sendJoinEvent(gen);
  }

  /// js-sdk の sendOrResendDelayedLeaveEvent。失敗したら delayed events なしで続ける。
  Future<void> _sendDelayedLeave(int gen) async {
    try {
      await _withRetry(gen, 'SendDelayedEvent', () async {
        // 退出処理が正しく判断できるよう、結果は直列化の中で記録する。
        _delayId = await api.sendDelayedStateEvent(
          roomId,
          kCallMemberEventType,
          stateKey,
          const {},
          delayMs: config.delayedLeaveEventDelayMs,
        );
        _expectedDelayedLeaveTs = _nowMs() + config.delayedLeaveEventDelayMs;
      });
    } on _Cancelled {
      rethrow;
    } on Object {
      // サーバーが未対応・無効などの場合は delayed events を使わずに参加する。
      _delayedEventsUsable = false;
      _delayId = null;
    }
  }

  /// js-sdk の sendJoinEvent。
  Future<void> _sendJoinEvent(int gen) async {
    final content = _makeContent(config.membershipExpiryMs);
    await _withRetry(gen, 'SendJoinEvent', () async {
      await api.sendStateEvent(roomId, kCallMemberEventType, stateKey, content);
      // 途中で退出が要求されていても、送れたという事実は直列化の中で記録する
      // （退出処理がこれを見て `{}` を送る）。
      _hasMemberEvent = true;
    });
    _checkGen(gen);
    _startTime = _nowMs();
    _lastSentTs = _startTime;
    _iterations = 1;
    _setStatus(RtcMembershipStatus.connected);
    _scheduleRefresh(gen);
    if (_delayedEventsUsable && _delayId != null) {
      // 状態イベントの送信で delayed event が取り消されるサーバー
      // （synapse#17810 未適用）もあるので、すぐに再始動して確認する。
      _scheduleRestart(gen, 0);
    }
  }

  Map<String, Object?> _makeContent(int expires) =>
      buildSessionMembershipContent(
        userId: userId,
        deviceId: deviceId,
        transports: _transports,
        expires: expires,
        createdTs: _hasMemberEvent ? (_ownCreatedTs ?? _startTime) : null,
        callIntent: config.callIntent,
      );

  void _scheduleRefresh(int gen) {
    _refreshTimer?.cancel();
    // js-sdk の computeNextExpiryActionTs。
    final at =
        _startTime +
        config.membershipExpiryMs * _iterations -
        config.headroomMs;
    _nextRefreshAt = at;
    final delay = at - _nowMs();
    _refreshTimer = Timer(
      Duration(milliseconds: delay < 0 ? 0 : delay),
      () => unawaited(_refresh(gen)),
    );
  }

  /// js-sdk の updateExpiryOnJoinedEvent。
  Future<void> _refresh(int gen) async {
    if (gen != _generation || !_active) return;
    final epoch = _joinEpoch;
    final next = _iterations + 1;
    final content = _makeContent(config.membershipExpiryMs * next);
    try {
      await _withRetry(gen, 'UpdateExpiry', () {
        // 待っている間に参加し直していたら、古い内容で上書きしない。
        if (epoch != _joinEpoch) throw const _Cancelled();
        return api.sendStateEvent(
          roomId,
          kCallMemberEventType,
          stateKey,
          content,
        );
      });
      _checkGen(gen);
      if (epoch != _joinEpoch) return;
      _iterations = next;
      _lastSentTs = _nowMs();
      _scheduleRefresh(gen);
    } on _Cancelled {
      return;
    } on Object catch (e) {
      _fail(gen, e);
    }
  }

  void _scheduleRestart(int gen, int delayMs) {
    _restartTimer?.cancel();
    _restartTimer = Timer(
      Duration(milliseconds: delayMs),
      () => unawaited(_restartDelayed(gen)),
    );
  }

  /// js-sdk の restartDelayedEvent（RestartDelayedEvent ループ）。
  Future<void> _restartDelayed(int gen) async {
    if (gen != _generation || !_active) return;
    final id = _delayId;
    if (id == null) return;
    try {
      await _withRetry(gen, 'RestartDelayedEvent', () async {
        try {
          await api.restartDelayedEvent(id);
        } on Object catch (e) {
          if (classifyRtcError(e) == RtcErrorKind.notFound) {
            throw _DelayedGone();
          }
          rethrow;
        }
      });
      _checkGen(gen);
      _expectedDelayedLeaveTs = _nowMs() + config.delayedLeaveEventDelayMs;
      _scheduleRestart(gen, config.delayedLeaveEventRestartMs);
    } on _Cancelled {
      return;
    } on _DelayedGone {
      _delayId = null;
      final expected = _expectedDelayedLeaveTs;
      try {
        if (expected != null && expected > _nowMs()) {
          // まだ送られるはずの時刻ではないので、取り消されただけ。予約し直す。
          await _sendDelayedLeave(gen);
          _checkGen(gen);
          if (_delayId != null) {
            _scheduleRestart(gen, config.delayedLeaveEventRestartMs);
          }
        } else {
          // サーバーが退出イベントを送ってしまった。最初から参加し直す。
          _joinEpoch++;
          _hasMemberEvent = false;
          _ownCreatedTs = null;
          _refreshTimer?.cancel();
          _setStatus(RtcMembershipStatus.connecting);
          await _joinFromScratch(gen);
        }
      } on _Cancelled {
        return;
      } on Object catch (e) {
        _fail(gen, e);
      }
    } on Object catch (e) {
      _fail(gen, e);
    }
  }

  /// セッションが計算したメンバーシップの一覧を渡す（js-sdk の onRTCSessionMemberUpdate）。
  ///
  /// 自分のメンバーシップが見つかれば `created_ts` を覚え、見つからなければ
  /// （送信直後の猶予を過ぎていれば）参加し直す。
  void onMembershipsChanged(List<RtcCallMembership> memberships) {
    if (!_active) return;
    RtcCallMembership? own;
    for (final m in memberships) {
      if (m.userId == userId &&
          m.deviceId == deviceId &&
          m.kind == RtcMembershipKind.session) {
        own = m;
        break;
      }
    }
    if (own != null) {
      _ownCreatedTs = own.createdTs;
      return;
    }
    if (!_hasMemberEvent || _rejoining) return;
    if (_nowMs() - _lastSentTs < config.ownMembershipMissingGraceMs) return;
    final gen = _generation;
    _rejoining = true;
    _joinEpoch++;
    _hasMemberEvent = false;
    _ownCreatedTs = null;
    _refreshTimer?.cancel();
    _setStatus(RtcMembershipStatus.connecting);
    unawaited(
      _joinFromScratch(gen)
          .catchError((Object e) {
            if (e is! _Cancelled) _fail(gen, e);
          })
          .whenComplete(() => _rejoining = false),
    );
  }

  /// 退出する。`{}` を送る（delayed leave event があればそれを今すぐ送らせる）。
  ///
  /// [timeout] を過ぎたら false で完了する（送信自体は裏で続く）。
  Future<bool> leave({Duration? timeout}) {
    if (!_active && !_hasMemberEvent && _delayId == null) {
      _setStatus(RtcMembershipStatus.disconnected);
      return Future.value(true);
    }
    _active = false;
    final gen = ++_generation;
    _refreshTimer?.cancel();
    _restartTimer?.cancel();
    _nextRefreshAt = null;
    for (final s in _sleeps.toList()) {
      s.cancel();
    }
    _setStatus(RtcMembershipStatus.disconnecting);
    final future = _doLeave(gen);
    if (timeout == null) return future;
    return Future.any([future, Future.delayed(timeout, () => false)]);
  }

  Future<bool> _doLeave(int gen) async {
    try {
      // 送信中の参加・更新が終わるのを待ってから状態を判断する。
      await _serial(() async {});
      final id = _delayId;
      if (id != null) {
        try {
          // js-sdk の sendScheduledDelayedLeaveEventOrFallbackToSendLeaveEvent。
          await _withRetry(
            gen,
            'SendScheduledDelayedLeaveEvent',
            () => api.sendDelayedEventNow(id),
          );
          _delayId = null;
          _hasMemberEvent = false;
        } on _Cancelled {
          rethrow;
        } on Object {
          _delayId = null;
          // 失敗したら自分で `{}` を送る。
        }
      }
      if (_hasMemberEvent) {
        await _withRetry(
          gen,
          'SendLeaveEvent',
          () => api.sendStateEvent(
            roomId,
            kCallMemberEventType,
            stateKey,
            const {},
          ),
        );
        _hasMemberEvent = false;
      }
      if (gen == _generation) _setStatus(RtcMembershipStatus.disconnected);
      return true;
    } on _Cancelled {
      return false;
    } on Object catch (e) {
      if (gen == _generation) {
        _setStatus(RtcMembershipStatus.failed);
        if (!_errorController.isClosed) _errorController.add(e);
      }
      return false;
    }
  }

  void _fail(int gen, Object error) {
    if (gen != _generation) return;
    _active = false;
    _refreshTimer?.cancel();
    _restartTimer?.cancel();
    _nextRefreshAt = null;
    _setStatus(RtcMembershipStatus.failed);
    if (!_errorController.isClosed) _errorController.add(error);
  }

  void _checkGen(int gen) {
    if (gen != _generation) throw const _Cancelled();
  }

  /// [op] を実行し、レート制限・ネットワークエラーならやり直す。
  /// API 呼び出しは [_serial] で直列化する（待機中は直列化の外）。
  Future<T> _withRetry<T>(
    int gen,
    String action,
    Future<T> Function() op,
  ) async {
    var rateLimitRetries = 0;
    var networkRetries = 0;
    while (true) {
      _checkGen(gen);
      try {
        return await _serial(() async {
          _checkGen(gen);
          return op();
        });
      } on _Cancelled {
        rethrow;
      } on _DelayedGone {
        rethrow;
      } on Object catch (e) {
        final kind = classifyRtcError(e);
        if (kind == RtcErrorKind.rateLimited) {
          if (rateLimitRetries >= config.maximumRateLimitRetryCount) {
            throw RtcMembershipException(
              'Exceeded maximum retries for $action attempts',
              e,
            );
          }
          rateLimitRetries++;
          await _sleep(gen, _retryAfterMs(e) ?? config.defaultRateLimitRetryMs);
          continue;
        }
        if (kind == RtcErrorKind.network) {
          if (networkRetries >= config.maximumNetworkErrorRetryCount) {
            throw RtcMembershipException(
              'Reached maximum (${config.maximumNetworkErrorRetryCount}) retries for $action',
              e,
            );
          }
          networkRetries++;
          await _sleep(gen, config.networkErrorRetryMs);
          continue;
        }
        rethrow;
      }
    }
  }

  Future<void> _sleep(int gen, int ms) async {
    final s = _Sleep(ms);
    _sleeps.add(s);
    try {
      await s.future;
    } finally {
      _sleeps.remove(s);
    }
    _checkGen(gen);
  }

  Future<void> dispose() async {
    _generation++;
    _active = false;
    _refreshTimer?.cancel();
    _restartTimer?.cancel();
    for (final s in _sleeps.toList()) {
      s.cancel();
    }
    await _statusController.close();
    await _errorController.close();
  }
}

class _DelayedGone implements Exception {}

/// 途中で打ち切れる待機。
class _Sleep {
  _Sleep(int ms) {
    _timer = Timer(Duration(milliseconds: ms), () {
      if (!_completer.isCompleted) _completer.complete();
    });
  }
  final _completer = Completer<void>();
  late final Timer _timer;
  Future<void> get future => _completer.future;
  void cancel() {
    _timer.cancel();
    if (!_completer.isCompleted) _completer.complete();
  }
}
