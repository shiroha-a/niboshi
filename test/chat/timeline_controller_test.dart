// タイムライン（TimelineNotifier）とスレッド履歴（threadHistoryProvider）の単体テスト。
// Issue #6（タイムライン更新のたびにスレッド履歴を再取得）/ #10（破棄後の state 更新）。

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix_voice/core/client_manager.dart';
import 'package:matrix_voice/features/chat/thread_panel.dart';
import 'package:matrix_voice/features/chat/timeline_controller.dart';
import 'package:matrix_voice/features/e2ee/key_backup.dart';
import 'package:mocktail/mocktail.dart';

class _MockClient extends Mock implements Client {}

class _MockRoom extends Mock implements Room {}

class _MockTimeline extends Mock implements Timeline {}

const _roomId = '!room:example.org';

void main() {
  setUpAll(() {
    registerFallbackValue(Direction.b);
  });

  late _MockClient client;
  late _MockRoom room;
  late _MockTimeline timeline;
  void Function()? onUpdate;

  ProviderContainer makeContainer() => ProviderContainer.test(
        overrides: [
          clientProvider.overrideWithValue(client),
          // 鍵の状態は今回のテストに関係ないので、決して完了しない Future にしておく。
          cryptoSetupInfoProvider
              .overrideWith((ref) => Completer<CryptoSetupInfo>().future),
        ],
      );

  setUp(() {
    client = _MockClient();
    room = _MockRoom();
    timeline = _MockTimeline();
    onUpdate = null;
    when(() => client.getRoomById(const RoomId(_roomId))).thenReturn(room);
    when(() => client.encryption).thenReturn(null);
    when(() => room.id).thenReturn(const RoomId(_roomId));
    when(() => room.client).thenReturn(client);
    when(() => room.getTimeline(onUpdate: any(named: 'onUpdate')))
        .thenAnswer((inv) async {
      onUpdate = inv.namedArguments[#onUpdate] as void Function()?;
      return timeline;
    });
    when(() => timeline.room).thenReturn(room);
    when(() => timeline.events).thenReturn(<Event>[]);
    when(() => timeline.canRequestHistory).thenReturn(false);
  });

  Future<void> waitDebounce() =>
      Future<void>.delayed(const Duration(milliseconds: 40));

  group('threadHistoryProvider', () {
    test('タイムラインが更新されてもスレッド履歴を取り直さない', () async {
      var fetches = 0;
      when(() => client.getRelatingEventsWithRelType(
            any(),
            any(),
            any(),
            from: any(named: 'from'),
            limit: any(named: 'limit'),
            dir: any(named: 'dir'),
          )).thenAnswer((_) async {
        fetches++;
        return GetRelatingEventsWithRelTypeResponse(chunk: []);
      });

      final container = makeContainer();
      const key = (roomId: _roomId, rootId: r'$root');
      // スレッドパネルと同じく、タイムラインと履歴の両方を購読する。
      container.listen(timelineProvider(_roomId), (_, _) {});
      container.listen(threadHistoryProvider(key), (_, _) {});

      await container.read(timelineProvider(_roomId).future);
      await container.read(threadHistoryProvider(key).future);
      expect(fetches, 1);

      // 新しいメッセージなどでタイムラインが何度も更新される。
      for (var i = 0; i < 3; i++) {
        onUpdate!();
        await waitDebounce();
      }
      expect(container.read(timelineProvider(_roomId)).value!.version, 3);
      await container.read(threadHistoryProvider(key).future);
      expect(fetches, 1);
    });
  });

  group('TimelineNotifier', () {
    test('過去の読み込み中に破棄されても例外にならない', () async {
      final history = Completer<void>();
      when(() => timeline.canRequestHistory).thenReturn(true);
      when(() => timeline.requestHistory(historyCount: any(named: 'historyCount')))
          .thenAnswer((_) => history.future);

      final container = makeContainer();
      final sub = container.listen(timelineProvider(_roomId), (_, _) {});
      await container.read(timelineProvider(_roomId).future);
      // build() の中で過去の読み込みが始まっている。
      verify(() => timeline.requestHistory(historyCount: 50)).called(1);

      // 画面を離れて autoDispose で破棄される。
      sub.close();
      await container.pump();
      verify(() => timeline.cancelSubscriptions()).called(1);

      // 破棄後に読み込みが終わっても state を更新しない（未捕捉の例外にならない）。
      final errors = <Object>[];
      await runZonedGuarded(() async {
        history.complete();
        await waitDebounce();
      }, (e, _) => errors.add(e));
      expect(errors, isEmpty);

      // 破棄後に届いた更新通知も無視される。
      await runZonedGuarded(() async {
        onUpdate!();
        await waitDebounce();
      }, (e, _) => errors.add(e));
      expect(errors, isEmpty);
    });

    test('タイムラインの取得中に破棄されたら購読を解除する', () async {
      final pending = Completer<Timeline>();
      when(() => room.getTimeline(onUpdate: any(named: 'onUpdate')))
          .thenAnswer((_) => pending.future);

      final container = makeContainer();
      final sub = container.listen(timelineProvider(_roomId), (_, _) {});
      sub.close();
      await container.pump();

      final errors = <Object>[];
      await runZonedGuarded(() async {
        pending.complete(timeline);
        await waitDebounce();
      }, (e, _) => errors.add(e));
      expect(errors, isEmpty);
      verify(() => timeline.cancelSubscriptions()).called(1);
      verifyNever(() => timeline.requestKeys(
          onlineKeyBackupOnly: any(named: 'onlineKeyBackupOnly')));
    });
  });
}
