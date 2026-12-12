// Android フォアグラウンドサービスの開始・更新・停止結果の扱い（Issue #29）のテスト。

import 'dart:async';

import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matrix_voice/platform/android_call_service.dart';

class _FakeBackend implements CallServiceBackend {
  final calls = <String>[];
  final texts = <String>[];
  final startResults = <ServiceRequestResult>[];
  final updateResults = <ServiceRequestResult>[];
  final stopResults = <ServiceRequestResult>[];
  Completer<void>? startGate;

  ServiceRequestResult _next(List<ServiceRequestResult> results) =>
      results.isEmpty ? const ServiceRequestSuccess() : results.removeAt(0);

  @override
  Future<ServiceRequestResult> start({required String text, required List<NotificationButton> buttons}) async {
    calls.add('start');
    texts.add(text);
    await startGate?.future;
    return _next(startResults);
  }

  @override
  Future<ServiceRequestResult> update({required String text, required List<NotificationButton> buttons}) async {
    calls.add('update');
    texts.add(text);
    return _next(updateResults);
  }

  @override
  Future<ServiceRequestResult> stop() async {
    calls.add('stop');
    return _next(stopResults);
  }
}

void main() {
  late _FakeBackend backend;
  late AndroidCallService service;

  setUp(() {
    backend = _FakeBackend();
    service = AndroidCallService(onToggleMute: () {}, onDisconnect: () {}, backend: backend);
  });

  test('開始に失敗したら稼働扱いにせず、次の更新で開始を再試行する', () async {
    backend.startResults.add(ServiceRequestFailure(error: ServiceTimeoutException()));

    await service.update(inCall: true, muted: false, roomName: 'a');
    expect(service.isRunning, isFalse);

    await service.update(inCall: true, muted: false, roomName: 'a');
    expect(backend.calls, ['start', 'start']);
    expect(service.isRunning, isTrue);
  });

  test('開始失敗後に通話を抜けると、遅れて起動した場合に備えて停止を呼ぶ', () async {
    backend.startResults.add(ServiceRequestFailure(error: ServiceTimeoutException()));

    await service.update(inCall: true, muted: false, roomName: 'a');
    expect(service.isRunning, isFalse);
    await service.update(inCall: false, muted: false);
    await service.dispose();
    expect(backend.calls, ['start', 'stop']);
  });

  test('開始失敗のあと停止できたら、以後は停止を呼ばない', () async {
    backend.startResults.add(ServiceRequestFailure(error: Exception('denied')));

    await service.update(inCall: true, muted: false, roomName: 'a');
    await service.update(inCall: false, muted: false);
    await service.update(inCall: false, muted: false);
    await service.dispose();
    expect(backend.calls, ['start', 'stop']);
  });

  test('再試行時に既に起動済みなら稼働扱いにして通知を更新する', () async {
    backend.startResults
      ..add(ServiceRequestFailure(error: ServiceTimeoutException()))
      ..add(ServiceRequestFailure(error: ServiceAlreadyStartedException()));

    await service.update(inCall: true, muted: false, roomName: 'a');
    await service.update(inCall: true, muted: true, roomName: 'a');
    expect(backend.calls, ['start', 'start', 'update']);
    expect(backend.texts.last, '#a（ミュート中）');
    expect(service.isRunning, isTrue);
  });

  test('更新時にサービスが止まっていたら開始からやり直す', () async {
    await service.update(inCall: true, muted: false, roomName: 'a');
    backend.updateResults.add(ServiceRequestFailure(error: ServiceNotStartedException()));

    await service.update(inCall: true, muted: true, roomName: 'a');
    expect(backend.calls, ['start', 'update', 'start']);
    expect(backend.texts.last, '#a（ミュート中）');
    expect(service.isRunning, isTrue);
  });

  test('更新時に止まっていて再開始も失敗したら、次回また開始を試みる', () async {
    await service.update(inCall: true, muted: false, roomName: 'a');
    backend.updateResults.add(ServiceRequestFailure(error: ServiceNotStartedException()));
    backend.startResults.add(ServiceRequestFailure(error: ServiceTimeoutException()));

    await service.update(inCall: true, muted: true, roomName: 'a');
    expect(service.isRunning, isFalse);

    await service.update(inCall: true, muted: true, roomName: 'a');
    expect(backend.calls, ['start', 'update', 'start', 'start']);
    expect(service.isRunning, isTrue);
  });

  test('更新失敗（その他）は次回同じ内容でも更新を再試行する', () async {
    await service.update(inCall: true, muted: false, roomName: 'a');
    backend.updateResults.add(ServiceRequestFailure(error: Exception('x')));

    await service.update(inCall: true, muted: true, roomName: 'a');
    await service.update(inCall: true, muted: true, roomName: 'a');
    expect(backend.calls, ['start', 'update', 'update']);
    expect(service.isRunning, isTrue);
  });

  test('停止に失敗したら稼働扱いのまま、次回の停止で再試行する', () async {
    await service.update(inCall: true, muted: false, roomName: 'a');
    backend.stopResults.add(ServiceRequestFailure(error: ServiceTimeoutException()));

    await service.update(inCall: false, muted: false);
    expect(service.isRunning, isTrue);

    await service.dispose();
    expect(backend.calls, ['start', 'stop', 'stop']);
    expect(service.isRunning, isFalse);
  });

  test('停止時に既に止まっていれば停止済みとして扱う', () async {
    await service.update(inCall: true, muted: false, roomName: 'a');
    backend.stopResults.add(ServiceRequestFailure(error: ServiceNotStartedException()));

    await service.update(inCall: false, muted: false);
    expect(service.isRunning, isFalse);
  });

  test('開始待ちの間に来た状態変化は直列に処理され二重開始しない', () async {
    final gate = backend.startGate = Completer<void>();

    final first = service.update(inCall: true, muted: false, roomName: 'a');
    final second = service.update(inCall: true, muted: true, roomName: 'a');
    await Future<void>.delayed(Duration.zero);
    expect(backend.calls, ['start']);

    gate.complete();
    await Future.wait([first, second]);
    expect(backend.calls, ['start', 'update']);
  });
}
