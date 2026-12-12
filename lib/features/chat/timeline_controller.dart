// ルームごとのタイムライン（SDK の Timeline を Riverpod で持つ）。

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:matrix/matrix.dart';

import '../../core/client_manager.dart';
import '../../core/logging.dart';
import '../e2ee/key_backup.dart';
import 'message_grouping.dart';

/// メインタイムラインに表示するイベントの種類。
const _visibleTypes = {
  EventTypes.Message,
  EventTypes.Sticker,
  EventTypes.Encrypted,
  EventTypes.RoomCreate,
  EventTypes.RoomMember,
  EventTypes.RoomName,
  EventTypes.RoomTopic,
  EventTypes.Encryption,
};

/// メインタイムラインに表示するか。
/// 編集・リアクション・スレッド内の返信・通話のシグナリングなどは出さない。
bool isVisibleInMainTimeline(Event e) {
  if (!_visibleTypes.contains(e.type)) return false;
  final rel = e.relationshipType;
  if (rel == RelationshipTypes.edit) return false;
  if (rel == RelationshipTypes.thread) return false;
  if (e.type == EventTypes.RoomMember) {
    // プロフィール変更（名前・アバターだけの変更）は出さない。
    final prev = e.prevContent?['membership'];
    if (prev == e.content['membership']) return false;
  }
  return true;
}

bool isMessageEvent(Event e) =>
    e.type == EventTypes.Message ||
    e.type == EventTypes.Sticker ||
    e.type == EventTypes.Encrypted;

GroupableItem<Event> toGroupable(Event e) => GroupableItem(
      value: e,
      senderId: e.senderId,
      time: e.originServerTs,
      isMessage: isMessageEvent(e),
      isReply: e.inReplyToEventId() != null,
    );

class TimelineData {
  const TimelineData({
    required this.timeline,
    required this.version,
    this.loadingHistory = false,
  });

  final Timeline timeline;

  /// Timeline の中身が変わるたびに増える（再描画のきっかけ）。
  final int version;
  final bool loadingHistory;

  Room get room => timeline.room;

  /// 表示する行（古い順）。
  List<TimelineRow<Event>> get rows => groupMessages([
        for (final e in timeline.events.reversed)
          if (isVisibleInMainTimeline(e)) toGroupable(e),
      ]);

  /// スレッドの返信（root の eventId → 返信の一覧、古い順）。
  Map<String, List<Event>> get threadReplies {
    final map = <String, List<Event>>{};
    for (final e in timeline.events.reversed) {
      if (e.relationshipType == RelationshipTypes.thread &&
          e.relationshipEventId != null) {
        map.putIfAbsent(e.relationshipEventId!, () => []).add(e);
      }
    }
    return map;
  }
}

class TimelineNotifier extends AsyncNotifier<TimelineData> {
  TimelineNotifier(this.roomId);
  final String roomId;

  Timeline? _timeline;
  int _version = 0;
  bool _loadingHistory = false;
  Timer? _debounce;

  @override
  Future<TimelineData> build() async {
    final client = ref.watch(clientProvider);
    final room = client.getRoomById(RoomId(roomId));
    if (room == null) throw StateError('ルームが見つかりません: $roomId');

    // await の間に破棄・再構築されたかを確かめるため、この build の Ref を持っておく。
    final buildRef = ref;
    final timeline = await room.getTimeline(onUpdate: _scheduleUpdate);
    if (!buildRef.mounted) {
      timeline.cancelSubscriptions();
      throw StateError('タイムラインは破棄されました: $roomId');
    }
    _timeline = timeline;
    ref.onDispose(() {
      _debounce?.cancel();
      _debounce = null;
      if (identical(_timeline, timeline)) _timeline = null;
      timeline.cancelSubscriptions();
    });
    // 暗号化されていて復号できないイベントの鍵を要求しておく。
    timeline.requestKeys(onlineKeyBackupOnly: false);
    // 検証や復元が完了したら、未復号イベントの鍵を改めて要求する。
    ref.listen(cryptoSetupInfoProvider, (prev, next) {
      if (prev?.value?.status != CryptoSetupStatus.ready &&
          next.value?.status == CryptoSetupStatus.ready) {
        timeline.requestKeys(onlineKeyBackupOnly: false);
      }
    });
    // 最初の表示に十分な件数がなければ過去を読み込む。
    if (timeline.events.where(isVisibleInMainTimeline).length < 30 &&
        timeline.canRequestHistory) {
      unawaited(loadMore());
    }
    return TimelineData(timeline: timeline, version: _version);
  }

  void _scheduleUpdate() {
    // 連続した更新は 1 フレームにまとめる。
    _debounce ??= Timer(const Duration(milliseconds: 16), () {
      _debounce = null;
      _emit();
    });
  }

  void _emit() {
    final t = _timeline;
    // 破棄後（読み込み完了や更新通知が遅れて届いた場合）は state を触らない。
    if (t == null || !ref.mounted) return;
    state = AsyncData(TimelineData(
      timeline: t,
      version: ++_version,
      loadingHistory: _loadingHistory,
    ));
  }

  /// 上にスクロールしたときに過去のメッセージを読み込む。
  Future<void> loadMore() async {
    final t = _timeline;
    if (t == null || _loadingHistory || !t.canRequestHistory) return;
    _loadingHistory = true;
    _emit();
    try {
      await t.requestHistory(historyCount: 50);
      t.requestKeys(onlineKeyBackupOnly: false);
    } catch (e, s) {
      log('chat').warning('過去のメッセージを読み込めません', e, s);
    } finally {
      _loadingHistory = false;
      _emit();
    }
  }

  /// 既読位置を最新にする。
  Future<void> markRead() async {
    final t = _timeline;
    if (t == null) return;
    final room = t.room;
    if (!room.isUnread && room.notificationCount == 0) return;
    try {
      await t.setReadMarker();
    } catch (e) {
      log('chat').fine('既読の送信に失敗: $e');
    }
  }
}

final timelineProvider = AsyncNotifierProvider.autoDispose
    .family<TimelineNotifier, TimelineData, String>(TimelineNotifier.new);
