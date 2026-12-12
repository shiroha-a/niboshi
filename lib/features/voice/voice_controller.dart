// 音声通話の制御（UI から使う唯一の入口）。
//
// Riverpod には依存しない素の Dart クラス。UI 側でラップして使う。
//
// ## 公開 API
//
// ```dart
// final vc = VoiceController(client, settings: savedSettings);
// vc.state / vc.stateStream                 // 自分の通話の状態（VoiceCallState）
// await vc.join(room);                      // 通話に参加（別ルームに参加中なら先に退出）
// await vc.leave();                         // 退出
// await vc.setMuted(true);                  // マイクミュート
// await vc.setDeafened(true);               // スピーカーミュート（自分のマイクもミュート）
// vc.setPttPressed(true);                   // PTT キーの押下状態
// await vc.setParticipantVolume(uid, did, 0.5);
// await vc.updateSettings(newSettings);     // デバイス・音声処理・VAD・入力モード
// vc.roomParticipants(room);                // サイドバー用（未参加ルームの通話参加者）
// vc.roomParticipantsChanged                // 参加者が変わったルーム ID
// vc.activeCallRoomIds                      // 通話が行われているルーム ID
// await vc.startMicTest(); vc.inputLevelDb; await vc.stopMicTest();
// await vc.listAudioDevices(); vc.audioDevicesChanged
// await vc.dispose();
// ```
//
// ## 参加の流れ（docs/design/implementation_plan.md「参加シーケンス」）
//
// 1. トランスポートの探索（/rtc/transports → well-known）
// 2. OpenID トークン → lk-jwt-service で JWT（`/sfu/get` → `/get_token` の順。
//    理由は rtc/livekit_token.dart の冒頭を参照）
// 3. LiveKit に接続し、マイクを publish（暗号化ルームでは E2EE を有効にする）
// 4. `org.matrix.msc3401.call.member` を送信（以後 expires の 80% ごとに更新）
// 5. 暗号化ルームでは `io.element.call.encryption_keys` で鍵を配る
//
// ## 送信の制御
//
// - ミュート/スピーカーミュート: LiveKit の mute（相手にミュートとして通知される）
// - VAD/PTT のゲート: 送信トラックの `enabled` を切り替える（相手にはミュートとして
//   通知しない。Discord と同じく「話していない」だけに見える）
// - VAD のレベルは、送信用とは別のメーター用トラックから測る（送信トラックを
//   無効化している間もレベルを測れるようにするため）。設定画面のマイクテストも同じ
//   メーターを使う。メーターが動かない環境では VAD は「常に開」になる。
// - 送信トラックをすべて無効にすると WebRTC が録音ごと止め、同じ録音から音を
//   受け取るメーターにも音が届かなくなる。デスクトップではメーターを常に
//   カスタムキャプチャ（録音を通らない）にし、Android ではメーターを動かしている
//   間は録音の継続を要求する（buildMeterCaptureOptions、android_recording.dart）。
//   それでもレベルが途絶えたら「常に開」に切り替える。

import 'dart:async';
import 'dart:io';

// flutter_webrtc は livekit_client 経由の推移的依存（Helper.setVolume に使う）。
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:http/http.dart' as http;
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:matrix/matrix.dart';
import 'package:meta/meta.dart';

import '../../core/logging.dart';
import 'android_recording.dart';
import 'audio_backend.dart';
import 'audio_settings.dart';
import 'rtc/call_membership.dart';
import 'rtc/key_transport.dart';
import 'rtc/livekit_token.dart';
import 'rtc/matrix_key_provider.dart';
import 'rtc/matrix_rtc_api.dart';
import 'rtc/matrix_rtc_session.dart';
import 'rtc/membership_manager.dart';
import 'rtc/transport_discovery.dart';
import 'stream_audio_settings.dart';
import 'vad_gate.dart';
import 'voice_models.dart';

/// デスクトップ（Linux / Windows）で RNNoise・入力ゲインのカスタムキャプチャが利用可能かどうか。
bool get rnnoiseSupported => Platform.isLinux || Platform.isWindows;

/// RNNoise カスタムキャプチャ制約（`rnnoise: true`）を運ぶ [lk.AudioCaptureOptions]。
///
/// 全モードで同一の `runtimeType` に揃えることで、`LocalAudioTrack.restartTrack`
/// による通話中のモード切替（オフ ↔ RNNoise）を安全に行う。
class MvAudioCaptureOptions extends lk.AudioCaptureOptions {
  const MvAudioCaptureOptions({
    super.deviceId,
    super.noiseSuppression = true,
    super.echoCancellation = true,
    super.autoGainControl = true,
    super.voiceIsolation = true,
    super.typingNoiseDetection = true,
    this.rnnoise = false,
    this.inputGainDb = kDefaultMicInputGainDb,
  });

  final bool rnnoise;
  final double inputGainDb;

  /// カスタムキャプチャ（RNNoise または入力ゲイン適用）を使うかどうか。
  bool get usesCustomCapturer => rnnoise || inputGainDb.abs() > 0.05;

  @override
  Map<String, dynamic> toMediaConstraintsMap() {
    final map = super.toMediaConstraintsMap();
    if (rnnoise) map['rnnoise'] = true;
    if (inputGainDb.abs() > 0.05) map['inputGainDb'] = inputGainDb;
    return map;
  }
}

/// [AudioSettings] から LiveKit の音声キャプチャオプションを組み立てる。
///
/// - Linux / Windows: `rnnoise` 時は `rnnoise: true` を付け WebRTC NS を無効にする。
///   `off` 時は RNNoise・WebRTC NS ともに無効（入力ゲイン 0 dB なら標準マイクキャプチャ・WebRTC AEC 利用可）。
/// - Android 等の非対応環境: `rnnoise` 選択時は WebRTC 標準 NS にフォールバックし、
///   ノイズ抑制の退行を防ぐ。
MvAudioCaptureOptions buildAudioCaptureOptions(
  AudioSettings settings, {
  bool? rnnoiseAvailable,
}) {
  final canCustom = rnnoiseAvailable ?? rnnoiseSupported;
  final wantNs = settings.noiseSuppressionMode == NoiseSuppressionMode.rnnoise;
  final useRnnoise = wantNs && canCustom;
  final useWebRtcNs = wantNs && !canCustom;
  final gainDb = canCustom
      ? clampMicInputGainDb(settings.inputGainDb)
      : kDefaultMicInputGainDb;
  final usesCustom = useRnnoise || gainDb.abs() > 0.05;
  return MvAudioCaptureOptions(
    deviceId: settings.inputDeviceId,
    noiseSuppression: useWebRtcNs,
    echoCancellation: usesCustom ? false : settings.echoCancellation,
    autoGainControl: settings.autoGainControl,
    voiceIsolation: useWebRtcNs,
    typingNoiseDetection: useWebRtcNs,
    rnnoise: useRnnoise,
    inputGainDb: gainDb,
  );
}

/// 入力レベル（VAD・マイクテスト）のメーター用キャプチャオプション。
///
/// デスクトップ（Linux / Windows）では、設定にかかわらず常にカスタムキャプチャ
/// （RNNoise）を使う。WebRTC 標準の取り込みは、送信中の音声トラックがすべて無効に
/// なると録音ごと止まる（webrtc-sdk の WebRtcVoiceEngine::OnChannelMuteStateChange）。
/// メーターも同じ録音から音を受け取るので、VAD でゲートを閉じた途端にレベルが
/// 届かなくなり、二度と開かなくなる。カスタムキャプチャはこの録音を通らない。
/// メーターのトラックは送信しないので、RNNoise やエコー除去なしでも通話には影響しない。
///
/// Android ではカスタムキャプチャがないので、送信用と同じオプションを使い、
/// 録音の継続をアプリ側から要求する（android_recording.dart）。
MvAudioCaptureOptions buildMeterCaptureOptions(
  AudioSettings settings, {
  bool? rnnoiseAvailable,
}) {
  final opts = buildAudioCaptureOptions(
    settings,
    rnnoiseAvailable: rnnoiseAvailable,
  );
  final canCustom = rnnoiseAvailable ?? rnnoiseSupported;
  if (!canCustom || opts.usesCustomCapturer) return opts;
  return MvAudioCaptureOptions(
    deviceId: opts.deviceId,
    noiseSuppression: false,
    echoCancellation: false,
    autoGainControl: opts.autoGainControl,
    voiceIsolation: false,
    typingNoiseDetection: false,
    rnnoise: true,
    inputGainDb: opts.inputGainDb,
  );
}

/// 自分の参加者タイルで「発話中」表示にするかどうかの判定。
///
/// 送信中かつ実際に音声が検出されているときだけ発話中とする（PTT キー押下のみの無音では光らせない）。
bool resolveLocalSpeaking({
  required bool transmitting,
  required bool livekitSpeaking,
  required double lastLevelDb,
  required double vadThresholdDb,
}) =>
    transmitting && (livekitSpeaking || lastLevelDb >= vadThresholdDb);

/// 入出力デバイス。
class VoiceAudioDevice {
  const VoiceAudioDevice({
    required this.id,
    required this.label,
    required this.isInput,
  });

  final String id;
  final String label;
  final bool isInput;

  @override
  bool operator ==(Object other) =>
      other is VoiceAudioDevice &&
      other.id == id &&
      other.label == label &&
      other.isInput == isInput;

  @override
  int get hashCode => Object.hash(id, label, isInput);

  @override
  String toString() => 'VoiceAudioDevice(${isInput ? 'in' : 'out'} $id $label)';
}

class VoiceController {
  VoiceController(
    this.client, {
    AudioSettings settings = const AudioSettings(),
    http.Client? httpClient,
    MatrixRtcSessionManager? sessionManager,
    this.tokenEndpointOrder = const [
      LivekitTokenEndpoint.sfuGet,
      LivekitTokenEndpoint.getToken,
    ],
    this.membershipConfig = const RtcMembershipConfig(),
    StreamAudioSettingsStore? streamAudioSettingsStore,
  }) : _settings = settings,
       _http = httpClient ?? http.Client(),
       _ownsHttp = httpClient == null,
       _streamAudioSettingsStore =
           streamAudioSettingsStore ?? const StreamAudioSettingsStore(),
       sessions = sessionManager ?? MatrixRtcSessionManager(client),
       _ownsSessions = sessionManager == null,
       _gate = VadGate(thresholdDb: settings.vadThresholdDb) {
    _state = VoiceCallState(inputMode: settings.inputMode);
    sessions.start();
    _sessionsSub = sessions.onRoomChanged.listen(_roomChanged.add);
    _roomMemberSub = client.onRoomState.stream.listen((update) {
      if (update.state.type != EventTypes.RoomMember) return;
      final userId = update.state.stateKey;
      if (userId == null) return;
      final isCallMember =
          sessions.membershipsFor(update.roomId).any((m) => m.userId == userId);
      if (_state.isActive && _state.roomId == update.roomId) {
        if (isCallMember || _state.participants.any((p) => p.userId == userId)) {
          _rebuildParticipants();
        }
        return;
      }
      if (isCallMember && !_roomChanged.isClosed) {
        _roomChanged.add(update.roomId);
      }
    });
  }

  /// スピーカーミュートを共有する LiveKit の参加者属性のキー（このアプリ独自）。
  static const deafenedAttribute = 'matrix_voice.deafened';

  final Client client;

  /// 全ルームの通話メンバーシップ。
  final MatrixRtcSessionManager sessions;
  final bool _ownsSessions;

  /// lk-jwt-service のエンドポイントを試す順番。
  final List<LivekitTokenEndpoint> tokenEndpointOrder;

  /// メンバーシップの送信設定。delayed events の使用はサーバーの対応状況で上書きする。
  final RtcMembershipConfig membershipConfig;

  final http.Client _http;
  final bool _ownsHttp;

  AudioSettings _settings;
  AudioSettings get settings => _settings;

  late VoiceCallState _state;
  VoiceCallState get state => _state;
  final _stateController = StreamController<VoiceCallState>.broadcast();
  Stream<VoiceCallState> get stateStream => _stateController.stream;

  final _roomChanged = StreamController<String>.broadcast();
  StreamSubscription<String>? _sessionsSub;
  StreamSubscription<Object?>? _roomMemberSub;

  /// 通話参加者が変わったルームの ID。
  Stream<String> get roomParticipantsChanged => _roomChanged.stream;

  final _level = StreamController<double>.broadcast();

  /// マイクの入力レベル（dBFS、-100〜0）。マイクテスト中か VAD 動作中だけ流れる。
  Stream<double> get inputLevelDb => _level.stream;

  // ---- 通話中だけ有効なもの ----
  int _generation = 0;
  Room? _room;
  lk.Room? _lkRoom;
  lk.EventsListener<lk.RoomEvent>? _lkListener;
  lk.LocalAudioTrack? _micTrack;
  RtcMembershipManager? _membership;
  MatrixRtcSession? _session;
  StreamSubscription<List<RtcCallMembership>>? _sessionSub;
  StreamSubscription<Object>? _membershipErrorSub;
  MatrixKeyProvider? _keyProvider;
  ToDeviceKeyTransport? _keyTransport;
  RtcEncryptionManager? _encryption;
  StreamSubscription<ToDeviceEvent>? _toDeviceSub;
  String? _localIdentity;
  Set<String> _publishTransportKeys = const {};
  LivekitTokenProvider? _tokenProvider;
  final Map<String, _SubscriberSfu> _subscriberSfus = {};
  final Set<String> _mutedStreamAudios = {};
  final Map<String, double> _streamAudioVolumes = {};
  final StreamAudioSettingsStore _streamAudioSettingsStore;

  /// 配信音声設定の復元処理（多重起動防止のため Future を保持する）。
  Future<void>? _streamAudioRestore;
  bool _streamAudioRestoreStarted = false;
  bool _streamAudioRestored = false;

  /// 復元前にユーザーがミュートを操作した配信 ID。
  ///
  /// 解除は集合から消すだけなので、操作した事実を別に覚えておかないと
  /// 遅れて届いた保存値で再ミュートされてしまう。
  final Set<String> _streamAudioMutedTouched = {};

  Timer? _streamAudioSaveTimer;

  /// 配信音声設定の保存を直列化するための実行中 Future。
  Future<void>? _streamAudioSave;
  bool _streamAudioSavePending = false;

  final Map<String, lk.RemoteVideoTrack> _videoTracks = {};
  String? _focusedStreamId;

  Iterable<lk.Room> get _allLkRooms sync* {
    if (_lkRoom != null) yield _lkRoom!;
    for (final s in _subscriberSfus.values) {
      if (s.room != null) yield s.room!;
    }
  }

  // ---- ユーザー操作の状態 ----
  // _selfMuted / _deafened は join() のたびに _settings の初期設定でリセットされる。
  bool _selfMuted = false;
  bool _deafened = false;
  bool _pttPressed = false;
  final Map<String, double> _volumes = {};

  // ---- 入力レベル・VAD ----
  final VadGate _gate;
  _MicLevelMeter? _meter;
  bool _micTest = false;
  bool _meterUnavailable = false;
  double _lastLevelDb = kSilenceDb;
  Timer? _meterWatchdog;

  /// メーターのレベルが途中で途絶えた。メーターを作り直すまで VAD は「常に開」にする。
  bool _meterStalled = false;

  /// Android で録音の継続を要求しているか。
  bool _keepingRecording = false;

  bool get micTestRunning => _micTest;

  void _emit(VoiceCallState s) {
    _state = s;
    if (!_stateController.isClosed) _stateController.add(s);
  }

  void _checkGen(int gen) {
    if (gen != _generation) throw const _JoinCancelled();
  }

  // ===================================================================
  // 参加・退出
  // ===================================================================

  /// [room] の通話に参加する。失敗しても例外は投げず、状態を failed にする。
  Future<void> join(Room room) async {
    if (_state.isActive) {
      if (_state.roomId == room.id) return;
      await leave();
    }
    final gen = ++_generation;
    _room = room;
    _selfMuted = _settings.joinWithMicMuted;
    _deafened = _settings.joinWithSpeakerMuted;
    _emit(
      VoiceCallState(
        roomId: room.id,
        status: VoiceConnectionStatus.connecting,
        selfMuted: _selfMuted,
        selfDeafened: _deafened,
        inputMode: _settings.inputMode,
        pttPressed: _pttPressed,
        e2ee: room.encrypted,
      ),
    );
    try {
      await _connect(gen, room);
    } on _JoinCancelled {
      return;
    } on Object catch (e) {
      if (gen != _generation) return;
      await _teardown(sendLeave: true);
      _emit(
        VoiceCallState(
          roomId: room.id,
          status: VoiceConnectionStatus.failed,
          selfMuted: _selfMuted,
          selfDeafened: _deafened,
          inputMode: _settings.inputMode,
          e2ee: room.encrypted,
          error: e.toString(),
        ),
      );
    }
  }

  Future<void> _connect(int gen, Room room) async {
    if (!audioBackendAvailable) throw const NoAudioBackendException();
    final userId = client.userID;
    final deviceId = client.deviceID;
    final homeserver = client.homeserver;
    if (userId == null || deviceId == null || homeserver == null) {
      throw StateError('ログインしていません');
    }
    final memberId = '$userId:$deviceId';

    // 1. トランスポート
    final discovery = RtcTransportDiscovery(
      homeserver: homeserver,
      accessToken: () => client.accessToken,
      serverName: userId.domain ?? homeserver.host,
      httpClient: _http,
    );
    final transport = await discovery.discoverPreferredLivekit();
    _checkGen(gen);

    // 2. JWT
    final tokens = LivekitTokenProvider(
      openIdToken: () => requestRtcOpenIdToken(client),
      httpClient: _http,
      endpointOrder: tokenEndpointOrder,
      homeserver: homeserver,
      accessToken: () => client.accessToken,
    );
    _tokenProvider = tokens;
    final serviceUrl = transport.livekitServiceUrl;
    final LivekitSfuConfig sfu;
    if (serviceUrl != null) {
      sfu = await tokens.getSfuConfig(
        serviceUrl: serviceUrl,
        roomId: room.id,
        userId: userId,
        deviceId: deviceId,
        memberId: memberId,
      );
    } else {
      sfu = await tokens.getSfuConfigViaHomeserver(
        sfuUrl: transport.url!,
        roomId: room.id,
        memberId: memberId,
        serverName: transport.serverName ?? userId.domain,
      );
    }
    _checkGen(gen);
    _localIdentity = sfu.identity.isNotEmpty ? sfu.identity : memberId;
    final sfuUrlKey = livekitUrlEndpointKey(sfu.url);
    _publishTransportKeys = {
      ...transport.endpointKeys,
      ?sfuUrlKey,
    };

    // 3. LiveKit
    final e2ee = room.encrypted;
    final keyProvider = e2ee ? await MatrixKeyProvider.create() : null;
    _checkGen(gen);
    _keyProvider = keyProvider;
    final lkRoom = lk.Room(
      roomOptions: lk.RoomOptions(
        adaptiveStream: true,
        defaultAudioCaptureOptions: _captureOptions(),
        defaultAudioPublishOptions: const lk.AudioPublishOptions(red: false),
        // フレームだけを暗号化する（Element Call と同じ。データチャネルは暗号化しない）。
        // ignore: deprecated_member_use
        e2eeOptions: keyProvider == null
            ? null
            : lk.E2EEOptions(keyProvider: keyProvider.keyProvider),
      ),
    );
    _lkRoom = lkRoom;
    final listener = lkRoom.createListener();
    _lkListener = listener;
    listener.listen((event) => _onLivekitEvent(gen, event));
    await lkRoom.connect(sfu.url, sfu.jwt);
    if (gen != _generation) {
      // 接続中に退出・別ルームへの参加が要求された。
      try {
        await lkRoom.disconnect();
        await lkRoom.dispose();
      } on Object {
        // 退出処理側で既に破棄されている。
      }
      throw const _JoinCancelled();
    }
    for (final p in lkRoom.remoteParticipants.values) {
      for (final pub in p.audioTrackPublications) {
        _checkGen(gen);
        final t = pub.track;
        if (t != null) {
          await _applyRemoteAudio(p.identity, t, source: pub.source);
        }
      }
    }
    _checkGen(gen);
    final outputId = _settings.outputDeviceId;
    if (outputId != null) {
      final out = await _findDevice(outputId, input: false);
      if (out != null) await lkRoom.setAudioOutputDevice(out);
    }
    await _publishDeafenedAttribute();

    // 4. メンバーシップの監視と E2EE の準備
    final session = sessions.sessionFor(room);
    _session = session;
    _sessionSub = session.onMembershipsChanged.listen(
      (list) => _onMembershipsChanged(gen, list),
    );
    if (e2ee) {
      _startEncryption(room, userId, deviceId, memberId, session);
      // 自分の最初の鍵を LiveKit に設定してから publish する。
      await _flushKeyOps();
    }
    _checkGen(gen);

    // 5. マイク
    final inputId = _settings.inputDeviceId;
    if (inputId != null) {
      final inDev = await _findDevice(inputId, input: true);
      if (inDev != null) {
        await lkRoom.setAudioInputDevice(inDev);
      } else {
        log('voice').warning('設定済みの入力デバイスが見つかりません: $inputId');
      }
    }
    final captureOpts = _captureOptions();
    log('voice').info(
      'マイクキャプチャ開始: deviceId=${captureOpts.deviceId ?? "(default)"} '
      'nsMode=${_settings.noiseSuppressionMode.name} rnnoise=${captureOpts.rnnoise} '
      'gainDb=${captureOpts.inputGainDb.toStringAsFixed(1)} '
      'ns=${captureOpts.noiseSuppression} aec=${captureOpts.echoCancellation} '
      'agc=${captureOpts.autoGainControl} mode=${_settings.inputMode.name}',
    );
    final track = await lk.LocalAudioTrack.create(captureOpts);
    _micTrack = track;
    if (gen != _generation) {
      await track.stop();
      throw const _JoinCancelled();
    }
    // 初期ミュート設定が有効な場合、publish 前にトラックを無効化して一瞬の音声漏れを防ぐ。
    // LiveKit へのミュート通知は publish 直後の _applyTransmit() で track.mute() により行う。
    if (_selfMuted || _deafened) {
      track.mediaStreamTrack.enabled = false;
    }
    await lkRoom.localParticipant?.publishAudioTrack(
      track,
      publishOptions: const lk.AudioPublishOptions(red: false),
    );
    _checkGen(gen);
    if (e2ee) await _applyOwnKeyIndex();
    await _applyTransmit();
    await _updateMeter();

    // 6. メンバーシップ
    final membership = RtcMembershipManager(
      api: MatrixRtcMembershipApi(client),
      roomId: room.id,
      userId: userId,
      deviceId: deviceId,
      // 旧い Element Call との互換のため livekit_alias（= ルーム ID）も載せる。
      transports: serviceUrl != null
          ? [
              RtcTransport.livekit(
                livekitServiceUrl: serviceUrl,
                livekitAlias: room.id,
              ),
            ]
          : [transport],
      roomVersion:
          room.getState(EventTypes.RoomCreate)?.content['room_version']
              as String?,
      config: membershipConfig.copyWith(
        // サーバーが MSC4140 を有効にしているときだけ delayed leave を使う。
        useDelayedEvents:
            membershipConfig.useDelayedEvents &&
            await serverSupportsDelayedEvents(client),
      ),
    );
    _membership = membership;
    _checkGen(gen);
    _membershipErrorSub = membership.errors.listen((e) {
      if (gen != _generation) return;
      unawaited(_failCall('メンバーシップを維持できませんでした: $e'));
    });
    await membership.join();
    _checkGen(gen);
    membership.onMembershipsChanged(session.memberships);
    _encryption?.onMembershipsUpdate();
    _syncSubscriberSfus(gen, session.memberships);

    _emit(
      _state.copyWith(
        status: VoiceConnectionStatus.connected,
        clearError: true,
      ),
    );
    _rebuildParticipants();
  }

  void _startEncryption(
    Room room,
    String userId,
    String deviceId,
    String memberId,
    MatrixRtcSession session,
  ) {
    final api = MatrixRtcToDeviceApi(client);
    final transport = ToDeviceKeyTransport(
      api: api,
      roomId: room.id,
      userId: userId,
      deviceId: deviceId,
      memberId: memberId,
    );
    _keyTransport = transport;
    _toDeviceSub = client.onToDeviceEvent.stream.listen((e) {
      final enc = e.encryptedContent;
      final senderKey = enc?['sender_key'];
      transport.handleToDeviceEvent(
        type: e.type,
        sender: e.senderId,
        content: e.content,
        wasEncrypted: enc != null,
        senderCurve25519Key: senderKey is String ? senderKey : null,
        knownDeviceCurve25519Key: api.curve25519KeyOf,
      );
    });
    final encryption = RtcEncryptionManager(
      userId: userId,
      deviceId: deviceId,
      memberId: memberId,
      ownBackendIdentities: [_localIdentity ?? memberId],
      getMemberships: () => session.memberships,
      transport: transport,
      onMediaKey: _onMediaKey,
    );
    _encryption = encryption;
    encryption
      ..join()
      ..onMembershipsUpdate();
  }

  final List<Future<void>> _keyOps = [];

  void _onMediaKey(RtcMediaKeyUpdate u) {
    final kp = _keyProvider;
    final subProviders = u.isLocal
        ? const <MatrixKeyProvider>[]
        : [
            for (final s in _subscriberSfus.values)
              if (s.keyProvider != null) s.keyProvider!,
          ];
    if (kp == null && subProviders.isEmpty) return;
    final op = () async {
      if (kp != null) {
        if (u.isLocal) {
          await kp.setKey(
            participantIdentity: u.backendIdentity,
            index: u.index,
            key: u.key,
          );
          // ネイティブの送信側 FrameCryptor は鍵インデックスを自動で切り替えないので、
          // 自分の鍵が変わったら明示的に切り替える（JS 版 LiveKit は setKey で切り替わる）。
          await _applyOwnKeyIndex(u.index);
        } else {
          try {
            await kp.setKey(
              participantIdentity: u.backendIdentity,
              index: u.index,
              key: u.key,
            );
          } on Object catch (e) {
            log('voice').fine('プライマリ SFU へのリモート鍵設定をスキップ: $e');
          }
        }
      }
      for (final skp in subProviders) {
        try {
          await skp.setKey(
            participantIdentity: u.backendIdentity,
            index: u.index,
            key: u.key,
          );
        } on Object catch (e) {
          log('voice').fine('サブスクライブ SFU への鍵設定をスキップ: $e');
        }
      }
    }();
    _keyOps.add(op);
    unawaited(op.whenComplete(() => _keyOps.remove(op)));
  }

  Future<void> _flushKeyOps() async {
    while (_keyOps.isNotEmpty) {
      await Future.wait(List.of(_keyOps));
    }
  }

  Future<void> _applyOwnKeyIndex([int? index]) async {
    final i = index ?? _encryption?.currentKeyIndex;
    final mgr = _lkRoom?.e2eeManager;
    if (i == null || mgr == null) return;
    try {
      await mgr.setKeyIndex(i);
    } on Object {
      // 送信トラックがまだ無い場合など。publish 後にもう一度呼ぶ。
    }
  }

  void _onMembershipsChanged(int gen, List<RtcCallMembership> list) {
    if (gen != _generation) return;
    _membership?.onMembershipsChanged(list);
    _encryption?.onMembershipsUpdate();
    _syncSubscriberSfus(gen, list);
    _rebuildParticipants();
    if (_volumes.isNotEmpty ||
        _mutedStreamAudios.isNotEmpty ||
        _streamAudioVolumes.isNotEmpty) {
      unawaited(_reapplyRemoteAudioStates(gen, list));
    }
  }

  /// メンバーシップより先にハッシュ化 ID の音声トラックを受信していた場合に
  /// 個別音量（マイク）および配信音声ミュート（画面共有）を再適用する。
  Future<void> _reapplyRemoteAudioStates(
    int gen,
    List<RtcCallMembership> memberships,
  ) async {
    if (gen != _generation || _deafened) return;
    final idMap = _buildIdentityKeyMap(memberships);
    for (final r in _allLkRooms) {
      for (final p in r.remoteParticipants.values) {
        if (gen != _generation || _deafened) return;
        final participantKey = _lookupIdentityKey(p.identity, idMap);
        final v = _volumes[participantKey];
        for (final pub in p.audioTrackPublications) {
          final t = pub.track;
          if (t == null) continue;
          if (pub.source == lk.TrackSource.screenShareAudio) {
            await _applyRemoteAudio(p.identity, t, source: pub.source);
            continue;
          }
          if (v == null) continue;
          try {
            await rtc.Helper.setVolume(v, t.mediaStreamTrack);
          } on Object {
            // 非対応または破棄済み。
          }
        }
      }
    }
  }

  /// 他参加者が publish している別 SFU（Multi-SFU）へのサブスクライブ接続を同期する。
  void _syncSubscriberSfus(int gen, List<RtcCallMembership> memberships) {
    if (gen != _generation) return;
    final room = _room;
    final tokens = _tokenProvider;
    final userId = client.userID;
    final deviceId = client.deviceID;
    if (room == null || tokens == null || userId == null || deviceId == null) {
      return;
    }
    final desired = selectSubscriberTransports(
      memberships: memberships,
      ownUserId: userId,
      ownDeviceId: deviceId,
      ownTransportKeys: _publishTransportKeys,
    );
    for (final key in _subscriberSfus.keys.toList()) {
      if (!desired.containsKey(key)) {
        unawaited(_removeSubscriberSfu(gen, key));
      }
    }
    for (final entry in desired.entries) {
      final existing = _subscriberSfus[entry.key];
      if (existing != null) {
        existing.target = entry.value;
        continue;
      }
      final sub = _SubscriberSfu(target: entry.value);
      _subscriberSfus[entry.key] = sub;
      unawaited(
        _connectSubscriberSfu(gen, sub, room, tokens, userId, deviceId),
      );
    }
  }

  Future<LivekitSfuConfig> _acquireSubscriberSfuConfig({
    required RtcSubscriberTarget target,
    required LivekitTokenProvider tokens,
    required String roomId,
    required String userId,
    required String deviceId,
    required String memberId,
  }) async {
    Object? lastError;
    for (final t in target.transports) {
      // 1. livekit_service_url がある場合は OpenID フロー（/sfu/get → /get_token）
      final serviceUrl = t.livekitServiceUrl?.trim();
      if (serviceUrl != null && serviceUrl.isNotEmpty) {
        try {
          return await tokens.getSfuConfig(
            serviceUrl: serviceUrl,
            roomId: roomId,
            userId: userId,
            deviceId: deviceId,
            memberId: memberId,
          );
        } on Object catch (e) {
          lastError = e;
          log('voice').fine(
            'リモート SFU (${target.key}) OpenID 取得に失敗、次を試行: $e',
          );
        }
      }
      // 2. url がある場合は MSC4195 CS API フロー（相手サーバーの server_name を指定）
      final url = t.url?.trim();
      if (url != null && url.isNotEmpty) {
        try {
          return await tokens.getSfuConfigViaHomeserver(
            sfuUrl: url,
            roomId: roomId,
            memberId: memberId,
            serverName: t.serverName ?? target.ownerServerName,
          );
        } on Object catch (e) {
          lastError = e;
          log('voice').fine(
            'リモート SFU (${target.key}) CS API 取得に失敗 (server_name=${t.serverName ?? target.ownerServerName}): $e',
          );
        }
      }
    }
    throw lastError ?? LivekitTokenException('リモート SFU の JWT を取得できませんでした');
  }

  Future<void> _connectSubscriberSfu(
    int gen,
    _SubscriberSfu sub,
    Room room,
    LivekitTokenProvider tokens,
    String userId,
    String deviceId,
  ) async {
    if (gen != _generation || sub.disposed || sub.connecting) return;
    sub.retryTimer?.cancel();
    sub.retryTimer = null;
    final myAttempt = ++sub.attempt;
    sub.connecting = true;
    final memberId = '$userId:$deviceId';
    lk.Room? localRoom;
    lk.EventsListener<lk.RoomEvent>? localListener;
    try {
      final target = sub.target;
      log('voice').info(
        'リモート SFU にサブスクライブ接続を開始: ${sub.key} '
        '(server=${target.ownerServerName}, transports=${target.transports.length})',
      );
      final sfu = await _acquireSubscriberSfuConfig(
        target: target,
        tokens: tokens,
        roomId: room.id,
        userId: userId,
        deviceId: deviceId,
        memberId: memberId,
      );
      if (gen != _generation || sub.disposed) return;

      final e2ee = room.encrypted;
      final keyProvider = e2ee ? await MatrixKeyProvider.create() : null;
      if (gen != _generation || sub.disposed) return;
      sub.keyProvider = keyProvider;

      // 既に受信済みのリモート鍵をスナップショットしてから接続前に投入する
      // （await 中の _keyRings 更新による ConcurrentModificationError を防ぐ）。
      final enc = _encryption;
      if (keyProvider != null && enc != null) {
        final existingKeys = enc.allKeys.where((u) => !u.isLocal).toList();
        for (final u in existingKeys) {
          if (gen != _generation || sub.disposed) return;
          await keyProvider.setKey(
            participantIdentity: u.backendIdentity,
            index: u.index,
            key: u.key,
          );
        }
      }
      if (gen != _generation || sub.disposed) return;

      final lkRoom = lk.Room(
        roomOptions: lk.RoomOptions(
          adaptiveStream: true,
          // ignore: deprecated_member_use
          e2eeOptions: keyProvider == null
              ? null
              : lk.E2EEOptions(keyProvider: keyProvider.keyProvider),
        ),
      );
      localRoom = lkRoom;
      sub.room = lkRoom;
      final listener = lkRoom.createListener();
      localListener = listener;
      sub.listener = listener;
      listener.listen((event) => _onSubscriberLivekitEvent(gen, sub, event));

      await lkRoom.connect(sfu.url, sfu.jwt);
      if (gen != _generation || sub.disposed) {
        await _disposeSubscriberRoom(sub);
        await _disposeLivekitPair(localListener, localRoom);
        return;
      }
      sub.retryCount = 0;

      for (final p in lkRoom.remoteParticipants.values) {
        for (final pub in p.audioTrackPublications) {
          if (gen != _generation || sub.disposed) return;
          final t = pub.track;
          if (t != null) {
            await _applyRemoteAudio(p.identity, t, source: pub.source);
          }
        }
      }
      if (gen != _generation || sub.disposed) return;
      final outputId = _settings.outputDeviceId;
      if (outputId != null) {
        final out = await _findDevice(outputId, input: false);
        if (gen != _generation || sub.disposed) return;
        if (out != null) {
          await lkRoom.setAudioOutputDevice(out);
        }
      }
      if (gen != _generation || sub.disposed) return;
      log('voice').info('リモート SFU にサブスクライブ接続完了: ${sub.key}');
      _rebuildParticipants();
    } on Object catch (e) {
      if (gen != _generation || sub.disposed) {
        await _disposeSubscriberRoom(sub);
        await _disposeLivekitPair(localListener, localRoom);
        return;
      }
      log('voice').warning('リモート SFU (${sub.key}) への接続に失敗しました', e);
      await _disposeSubscriberRoom(sub);
      await _disposeLivekitPair(localListener, localRoom);
      _scheduleSubscriberRetry(gen, sub, room, tokens, userId, deviceId);
    } finally {
      if (sub.attempt == myAttempt) sub.connecting = false;
    }
  }

  Future<void> _disposeLivekitPair(
    lk.EventsListener<lk.RoomEvent>? listener,
    lk.Room? lkRoom,
  ) async {
    try {
      await listener?.dispose();
    } on Object {
      // 破棄済み。
    }
    try {
      await lkRoom?.disconnect();
    } on Object {
      // 既に切断されている。
    }
    try {
      await lkRoom?.dispose();
    } on Object {
      // 破棄済み。
    }
  }

  void _scheduleSubscriberRetry(
    int gen,
    _SubscriberSfu sub,
    Room room,
    LivekitTokenProvider tokens,
    String userId,
    String deviceId,
  ) {
    if (gen != _generation || sub.disposed) return;
    final shift = sub.retryCount < 4 ? sub.retryCount : 4;
    final delaySec = (2 << shift).clamp(2, 30);
    sub.retryCount++;
    sub.retryTimer?.cancel();
    sub.retryTimer = Timer(Duration(seconds: delaySec), () {
      if (gen != _generation || sub.disposed) return;
      unawaited(
        _connectSubscriberSfu(gen, sub, room, tokens, userId, deviceId),
      );
    });
  }

  void _onSubscriberLivekitEvent(
    int gen,
    _SubscriberSfu sub,
    lk.RoomEvent event,
  ) {
    if (gen != _generation || sub.disposed) return;
    switch (event) {
      case lk.RoomDisconnectedEvent(:final reason):
        // connect() 中の失敗による切断は _connectSubscriberSfu の catch 側でリトライする。
        if (reason != lk.DisconnectReason.clientInitiated && !sub.connecting) {
          log('voice').warning(
            'リモート SFU (${sub.key}) から切断されました（${reason?.name}）',
          );
          final room = _room;
          final tokens = _tokenProvider;
          final userId = client.userID;
          final deviceId = client.deviceID;
          if (room != null &&
              tokens != null &&
              userId != null &&
              deviceId != null) {
            unawaited(() async {
              await _disposeSubscriberRoom(sub);
              _scheduleSubscriberRetry(
                gen,
                sub,
                room,
                tokens,
                userId,
                deviceId,
              );
            }());
          }
        }
      case lk.TrackSubscribedEvent(:final participant, :final publication, :final track):
        if (track is lk.RemoteAudioTrack) {
          log('voice').info(
            'リモート SFU (${sub.key}) の音声トラックを購読: '
            'identity=${participant.identity} source=${publication.source.name}',
          );
          unawaited(
            _applyRemoteAudio(
              participant.identity,
              track,
              source: publication.source,
            ),
          );
        } else if (track is lk.RemoteVideoTrack) {
          log('voice').info(
            'リモート SFU (${sub.key}) の映像トラックを購読: '
            'identity=${participant.identity} source=${publication.source.name}',
          );
        }
      case lk.TrackE2EEStateEvent(:final participant, :final state):
        if (state != lk.E2EEState.kOk && state != lk.E2EEState.kNew) {
          log('voice').warning(
            'リモート SFU (${sub.key}) E2EE 状態: identity=${participant.identity} state=${state.name}',
          );
        }
      default:
        break;
    }
    _rebuildParticipants();
  }

  Future<void> _removeSubscriberSfu(int gen, String key) async {
    final sub = _subscriberSfus.remove(key);
    if (sub == null) return;
    sub.disposed = true;
    sub.retryTimer?.cancel();
    sub.retryTimer = null;
    await _disposeSubscriberRoom(sub);
    if (gen == _generation) _rebuildParticipants();
  }

  Future<void> _disposeSubscriberRoom(_SubscriberSfu sub) async {
    final listener = sub.listener;
    sub.listener = null;
    final lkRoom = sub.room;
    sub.room = null;
    sub.keyProvider = null;
    await _disposeLivekitPair(listener, lkRoom);
  }

  /// 通話から退出する。
  Future<void> leave() async {
    _generation++;
    final roomId = _state.roomId;
    await _teardown(sendLeave: true);
    _emit(
      VoiceCallState(
        selfMuted: _selfMuted,
        selfDeafened: _deafened,
        inputMode: _settings.inputMode,
      ),
    );
    if (roomId != null && !_roomChanged.isClosed) _roomChanged.add(roomId);
    // 退出直後に終了しても直前の音量変更を失わないようにする。
    await _flushStreamAudioSave();
  }

  Future<void> _failCall(String message) async {
    final roomId = _state.roomId;
    final e2ee = _state.e2ee;
    _generation++;
    await _teardown(sendLeave: true);
    _emit(
      VoiceCallState(
        roomId: roomId,
        status: VoiceConnectionStatus.failed,
        selfMuted: _selfMuted,
        selfDeafened: _deafened,
        inputMode: _settings.inputMode,
        e2ee: e2ee,
        error: message,
      ),
    );
  }

  Future<void> _teardown({required bool sendLeave}) async {
    // 最初の await より前に全サブスクライブ SFU のタイマーを停止し、新規接続・再試行を防ぐ。
    final subs = _subscriberSfus.values.toList();
    _subscriberSfus.clear();
    for (final sub in subs) {
      sub.disposed = true;
      sub.retryTimer?.cancel();
      sub.retryTimer = null;
    }
    final membership = _membership;
    _membership = null;
    await _membershipErrorSub?.cancel();
    _membershipErrorSub = null;
    await _sessionSub?.cancel();
    _sessionSub = null;
    _session = null;
    if (membership != null) {
      if (sendLeave) {
        try {
          await membership.leave(timeout: const Duration(seconds: 5));
        } on Object {
          // 送れなくても expires で消える。
        }
      }
      await membership.dispose();
    }
    await _toDeviceSub?.cancel();
    _toDeviceSub = null;
    await _encryption?.leave();
    _encryption = null;
    await _keyTransport?.dispose();
    _keyTransport = null;
    _keyOps.clear();
    final listener = _lkListener;
    _lkListener = null;
    await listener?.dispose();
    final track = _micTrack;
    _micTrack = null;
    final lkRoom = _lkRoom;
    _lkRoom = null;
    try {
      await lkRoom?.disconnect();
    } on Object {
      // 既に切断されている。
    }
    try {
      await track?.stop();
    } on Object {
      // 既に止まっている。
    }
    try {
      await lkRoom?.dispose();
    } on Object {
      // 破棄済み。
    }
    if (subs.isNotEmpty) {
      await Future.wait(subs.map(_disposeSubscriberRoom));
    }
    _publishTransportKeys = const {};
    _tokenProvider = null;
    _keyProvider = null;
    _room = null;
    _localIdentity = null;
    _videoTracks.clear();
    // 配信音声の音量・ローカルミュートは通話をまたいで記憶するためクリアしない。
    _focusedStreamId = null;
    _gate.reset();
    await _updateMeter();
  }

  // ===================================================================
  // LiveKit のイベント
  // ===================================================================

  void _onLivekitEvent(int gen, lk.RoomEvent event) {
    if (gen != _generation) return;
    switch (event) {
      case lk.RoomReconnectingEvent():
      case lk.RoomAttemptReconnectEvent():
        if (_state.status == VoiceConnectionStatus.connected) {
          _emit(_state.copyWith(status: VoiceConnectionStatus.reconnecting));
        }
      case lk.RoomReconnectedEvent():
        if (_state.status == VoiceConnectionStatus.reconnecting) {
          _emit(_state.copyWith(status: VoiceConnectionStatus.connected));
        }
        unawaited(_publishDeafenedAttribute());
      case lk.RoomDisconnectedEvent(:final reason):
        if (reason != lk.DisconnectReason.clientInitiated && _state.isActive) {
          unawaited(_failCall('SFU から切断されました（${reason?.name}）'));
          return;
        }
      case lk.TrackSubscribedEvent(:final participant, :final publication, :final track):
        if (track is lk.RemoteAudioTrack) {
          log('voice').info(
            'プライマリ SFU の音声トラックを購読: '
            'identity=${participant.identity} source=${publication.source.name}',
          );
          unawaited(
            _applyRemoteAudio(
              participant.identity,
              track,
              source: publication.source,
            ),
          );
        } else if (track is lk.RemoteVideoTrack) {
          log('voice').info(
            'プライマリ SFU の映像トラックを購読: '
            'identity=${participant.identity} source=${publication.source.name}',
          );
        }
      case lk.TrackE2EEStateEvent(:final participant, :final state):
        if (state != lk.E2EEState.kOk && state != lk.E2EEState.kNew) {
          log('voice').warning(
            'プライマリ SFU E2EE 状態: identity=${participant.identity} state=${state.name}',
          );
        }
      default:
        break;
    }
    _rebuildParticipants();
  }

  Future<void> _applyRemoteAudio(
    String identity,
    lk.RemoteAudioTrack track, {
    required lk.TrackSource source,
  }) async {
    try {
      final participantKey = _keyForIdentity(identity);
      if (source == lk.TrackSource.screenShareAudio) {
        final streamId =
            '$participantKey|${VoiceVideoSource.screenShare.name}';
        if (_deafened || _mutedStreamAudios.contains(streamId)) {
          await track.disable();
        } else {
          await track.enable();
          final v = _streamAudioVolumes[streamId] ?? kDefaultParticipantVolume;
          await rtc.Helper.setVolume(v, track.mediaStreamTrack);
        }
        return;
      }
      if (_deafened) {
        await track.disable();
      } else {
        await track.enable();
        final v = _volumes[participantKey];
        if (v != null) await rtc.Helper.setVolume(v, track.mediaStreamTrack);
      }
    } on Object {
      // 破棄済みのトラックなど。
    }
  }

  /// LiveKit の参加者 ID（`<user_id>:<device_id>` または MSC4195 ハッシュ化 ID）を
  /// VoiceParticipant.key に変換する。
  String _keyForIdentity(
    String identity, [
    Iterable<RtcCallMembership>? memberships,
  ]) => resolveIdentityKey(
    identity,
    memberships ?? _session?.memberships ?? const [],
  );

  /// LiveKit の参加者 ID をメンバーシップ一覧から VoiceParticipant.key に解決する。
  /// ハッシュ化 ID の場合はメンバーシップの [RtcCallMembership.backendIdentities] と照合し、
  /// 見つからなければレガシー形式（`@user:server:DEVICE`）を分解する。
  static String resolveIdentityKey(
    String identity,
    Iterable<RtcCallMembership> memberships,
  ) {
    for (final m in memberships) {
      if (m.backendIdentities.contains(identity)) return m.key;
    }
    final parsed = parseLegacyIdentity(identity);
    return parsed == null ? identity : '${parsed.userId}|${parsed.deviceId}';
  }

  /// `@user:server:DEVICE` を分解する（デバイス ID は最後の `:` 以降）。
  static ({String userId, String deviceId})? parseLegacyIdentity(
    String identity,
  ) {
    if (!identity.startsWith('@')) return null;
    final i = identity.lastIndexOf(':');
    final first = identity.indexOf(':');
    if (i <= first) return null;
    return (
      userId: identity.substring(0, i),
      deviceId: identity.substring(i + 1),
    );
  }

  static Map<String, String> _buildIdentityKeyMap(
    Iterable<RtcCallMembership> memberships,
  ) {
    final map = <String, String>{};
    for (final m in memberships) {
      for (final id in m.backendIdentities) {
        map[id] = m.key;
      }
    }
    return map;
  }

  static String _lookupIdentityKey(
    String identity,
    Map<String, String> identityMap,
  ) {
    final mapped = identityMap[identity];
    if (mapped != null) return mapped;
    final parsed = parseLegacyIdentity(identity);
    return parsed == null ? identity : '${parsed.userId}|${parsed.deviceId}';
  }

  /// ハッシュ化 ID ベースだった配信 ID を、メンバーシップ解決後の正規 ID へ移行する。
  static String migrateStreamId(
    String streamId,
    Map<String, String> identityMap,
  ) {
    final sep = streamId.lastIndexOf('|');
    if (sep <= 0) return streamId;
    final rawKey = streamId.substring(0, sep);
    final suffix = streamId.substring(sep);
    final resolved = identityMap[rawKey];
    return resolved == null ? streamId : '$resolved$suffix';
  }

  // ===================================================================
  // 参加者一覧
  // ===================================================================

  void _rebuildParticipants() {
    final room = _room;
    if (room == null || !_state.isActive) return;
    final memberships = _session?.memberships ?? const <RtcCallMembership>[];
    final identityMap = _buildIdentityKeyMap(memberships);
    // メンバーシップ遅延到着でハッシュ化 ID が解決された場合、配信ミュート・音量・選択状態を引き継ぐ。
    if (identityMap.isNotEmpty) {
      migrateStreamAudioKeys(identityMap);
      if (_focusedStreamId != null) {
        _focusedStreamId = migrateStreamId(_focusedStreamId!, identityMap);
      }
    }
    final lkRoom = _lkRoom;
    final me = client.userID;
    final myDevice = client.deviceID;
    final remoteByKey = <String, lk.RemoteParticipant>{};
    final nextVideoTracks = <String, lk.RemoteVideoTrack>{};
    final videoMetaByStreamId =
        <String, ({String participantKey, VoiceVideoSource source})>{};
    final screenShareAudioKeys = <String>{};
    for (final r in _allLkRooms) {
      for (final p in r.remoteParticipants.values) {
        final key = _lookupIdentityKey(p.identity, identityMap);
        final existing = remoteByKey[key];
        if (existing == null || _preferRemoteParticipant(p, existing)) {
          remoteByKey[key] = p;
        }
        for (final pub in p.audioTrackPublications) {
          if (pub.source == lk.TrackSource.screenShareAudio &&
              !pub.muted &&
              pub.track != null) {
            screenShareAudioKeys.add(key);
          }
        }
        for (final pub in p.videoTrackPublications) {
          final track = pub.track;
          if (pub.muted || track == null) continue;
          final source = switch (pub.source) {
            lk.TrackSource.screenShareVideo => VoiceVideoSource.screenShare,
            lk.TrackSource.camera => VoiceVideoSource.camera,
            _ => null,
          };
          if (source == null) continue;
          final streamId = '$key|${source.name}';
          nextVideoTracks[streamId] = track;
          videoMetaByStreamId[streamId] = (participantKey: key, source: source);
        }
      }
    }
    _videoTracks
      ..clear()
      ..addAll(nextVideoTracks);
    final out = <VoiceParticipant>[];
    final participantByKey = <String, VoiceParticipant>{};
    final seen = <String>{};
    VoiceParticipant build(String userId, String deviceId) {
      final key = '$userId|$deviceId';
      final isLocal = userId == me && deviceId == myDevice;
      final base = _baseParticipant(room, userId, deviceId, isLocal: isLocal);
      if (isLocal) {
        final local = lkRoom?.localParticipant;
        final speaking = resolveLocalSpeaking(
          transmitting: _state.transmitting,
          livekitSpeaking: local?.isSpeaking ?? false,
          lastLevelDb: _lastLevelDb,
          vadThresholdDb: _settings.vadThresholdDb,
        );
        return base.copyWith(
          isSpeaking: speaking,
          isMuted: _selfMuted || _deafened,
          isDeafened: _deafened,
          quality: _quality(local?.connectionQuality),
        );
      }
      final p = remoteByKey[key];
      if (p == null) return base.copyWith(volume: _volumes[key]);
      return base.copyWith(
        isSpeaking: p.isSpeaking,
        isMuted: p.isMuted,
        isDeafened: p.attributes[deafenedAttribute] == 'true',
        quality: _quality(p.connectionQuality),
        volume: _volumes[key],
      );
    }

    void addParticipant(String userId, String deviceId) {
      final vp = build(userId, deviceId);
      out.add(vp);
      participantByKey[vp.key] = vp;
    }

    for (final m in memberships) {
      if (!seen.add(m.key)) continue;
      addParticipant(m.userId, m.deviceId);
    }
    // メンバーシップがまだ sync で届いていない自分も表示する。
    if (me != null && myDevice != null && seen.add('$me|$myDevice')) {
      addParticipant(me, myDevice);
    }
    // メンバーシップが無いが SFU にはいる参加者（期限切れ直前など）。
    for (final e in remoteByKey.entries) {
      if (seen.contains(e.key)) continue;
      final parsed = parseLegacyIdentity(e.value.identity);
      if (parsed == null) continue;
      seen.add(e.key);
      addParticipant(parsed.userId, parsed.deviceId);
    }

    // 映像配信一覧を構築する（画面共有を優先、参加者順を維持）。
    final streams = <VoiceVideoStream>[];
    for (final source in const [
      VoiceVideoSource.screenShare,
      VoiceVideoSource.camera,
    ]) {
      for (final vp in out) {
        final streamId = '${vp.key}|${source.name}';
        final track = nextVideoTracks[streamId];
        if (track == null) continue;
        final hasAudio =
            source == VoiceVideoSource.screenShare &&
            screenShareAudioKeys.contains(vp.key);
        streams.add(
          VoiceVideoStream(
            streamId: streamId,
            userId: vp.userId,
            deviceId: vp.deviceId,
            displayName: vp.displayName,
            avatarUrl: vp.avatarUrl,
            source: source,
            trackId: track.sid ?? '${identityHashCode(track)}',
            hasAudio: hasAudio,
            isAudioMuted: hasAudio && _mutedStreamAudios.contains(streamId),
            audioVolume:
                _streamAudioVolumes[streamId] ?? kDefaultParticipantVolume,
          ),
        );
      }
    }
    // 参加者一覧にまだ無いが映像トラックが届いているリモート参加者も補完する。
    for (final e in videoMetaByStreamId.entries) {
      if (streams.any((s) => s.streamId == e.key)) continue;
      final track = nextVideoTracks[e.key];
      if (track == null) continue;
      final meta = e.value;
      final vp = participantByKey[meta.participantKey];
      final parts = meta.participantKey.split('|');
      final uid = vp?.userId ?? parts.first;
      final did = vp?.deviceId ?? (parts.length > 1 ? parts[1] : '');
      final hasAudio =
          meta.source == VoiceVideoSource.screenShare &&
          screenShareAudioKeys.contains(meta.participantKey);
      streams.add(
        VoiceVideoStream(
          streamId: e.key,
          userId: uid,
          deviceId: did,
          displayName: vp?.displayName ?? uid,
          avatarUrl: vp?.avatarUrl,
          source: meta.source,
          trackId: track.sid ?? '${identityHashCode(track)}',
          hasAudio: hasAudio,
          isAudioMuted: hasAudio && _mutedStreamAudios.contains(e.key),
          audioVolume: _streamAudioVolumes[e.key] ?? kDefaultParticipantVolume,
        ),
      );
    }

    if (_focusedStreamId != null &&
        !streams.any((s) => s.streamId == _focusedStreamId)) {
      _focusedStreamId = null;
    }

    final participantsUnchanged = _listEquals(out, _state.participants);
    final streamsUnchanged = _listEquals(streams, _state.videoStreams);
    final focusUnchanged = _focusedStreamId == _state.focusedStreamId;
    if (participantsUnchanged && streamsUnchanged && focusUnchanged) return;
    _emit(
      _state.copyWith(
        participants: List.unmodifiable(out),
        videoStreams: List.unmodifiable(streams),
        focusedStreamId: _focusedStreamId,
        clearFocusedStreamId: _focusedStreamId == null,
      ),
    );
    if (!participantsUnchanged && !_roomChanged.isClosed) {
      _roomChanged.add(room.id);
    }
  }

  VoiceParticipant _baseParticipant(
    Room room,
    String userId,
    String deviceId, {
    bool isLocal = false,
  }) {
    final user = room.unsafeGetUserFromMemoryOrFallback(UserId(userId));
    return VoiceParticipant(
      userId: userId,
      deviceId: deviceId,
      displayName: user.calcDisplayname(),
      avatarUrl: user.avatarUrl,
      isLocal: isLocal,
      volume: _volumes['$userId|$deviceId'] ?? kDefaultParticipantVolume,
    );
  }

  static bool _preferRemoteParticipant(
    lk.RemoteParticipant candidate,
    lk.RemoteParticipant existing,
  ) {
    // Multi-SFU では相手がこちらの SFU に受信専用で接続し、別 SFU に音声・映像を publish
    // しているため、同一参加者が複数 SFU に現れる。メディアトラックを持つ方を優先する。
    final candHasMedia =
        candidate.audioTrackPublications.isNotEmpty ||
        candidate.videoTrackPublications.isNotEmpty;
    final existHasMedia =
        existing.audioTrackPublications.isNotEmpty ||
        existing.videoTrackPublications.isNotEmpty;
    if (candHasMedia != existHasMedia) return candHasMedia;
    if (candidate.isSpeaking != existing.isSpeaking) {
      return candidate.isSpeaking;
    }
    return false;
  }

  static VoiceQuality _quality(lk.ConnectionQuality? q) => switch (q) {
    lk.ConnectionQuality.excellent => VoiceQuality.excellent,
    lk.ConnectionQuality.good => VoiceQuality.good,
    lk.ConnectionQuality.poor || lk.ConnectionQuality.lost => VoiceQuality.poor,
    _ => VoiceQuality.unknown,
  };

  static bool _listEquals<T>(List<T> a, List<T> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// サイドバー用: [room] の通話参加者。
  ///
  /// 自分が参加中のルームなら LiveKit の情報で補完した一覧、それ以外はルーム状態の
  /// メンバーシップから作った一覧（発話中などは分からない）を返す。
  List<VoiceParticipant> roomParticipants(Room room) {
    if (_state.isActive && _state.roomId == room.id) {
      return _state.participants;
    }
    final me = client.userID;
    final myDevice = client.deviceID;
    final seen = <String>{};
    return [
      for (final m in sessions.sessionFor(room).memberships)
        if (seen.add(m.key))
          _baseParticipant(
            room,
            m.userId,
            m.deviceId,
            isLocal: m.userId == me && m.deviceId == myDevice,
          ),
    ];
  }

  /// 通話が行われている（参加者が 1 人以上いる）ルームの ID。
  Set<String> get activeCallRoomIds => sessions.activeCalls.keys.toSet();

  // ===================================================================
  // ミュート・スピーカーミュート・PTT・音量
  // ===================================================================

  Future<void> setMuted(bool muted) async {
    _selfMuted = muted;
    if (!muted && _deafened) {
      // Discord と同じく、スピーカーミュート中にマイクを戻したら両方解除する。
      await setDeafened(false);
      return;
    }
    _emit(_state.copyWith(selfMuted: muted));
    await _applyTransmit();
    await _updateMeter();
    _rebuildParticipants();
  }

  Future<void> setDeafened(bool deafened) async {
    _deafened = deafened;
    _emit(_state.copyWith(selfMuted: _selfMuted, selfDeafened: deafened));
    for (final r in _allLkRooms) {
      for (final p in r.remoteParticipants.values) {
        for (final pub in p.audioTrackPublications) {
          final t = pub.track;
          if (t != null) {
            await _applyRemoteAudio(p.identity, t, source: pub.source);
          }
        }
      }
    }
    await _publishDeafenedAttribute();
    await _applyTransmit();
    await _updateMeter();
    _rebuildParticipants();
  }

  Future<void> _publishDeafenedAttribute() async {
    final local = _lkRoom?.localParticipant;
    if (local == null) return;
    try {
      await local.setAttributes({
        deafenedAttribute: _deafened ? 'true' : 'false',
      });
    } on Object {
      // JWT に属性更新の権限が無い場合は共有できないだけ。
    }
  }

  /// PTT キーの押下状態。入力モードが PTT のときだけ送信に影響する。
  void setPttPressed(bool pressed) {
    if (_pttPressed == pressed) return;
    _pttPressed = pressed;
    _emit(_state.copyWith(pttPressed: pressed));
    unawaited(_applyTransmit());
  }

  /// 参加者ごとの再生音量（0.0〜2.0、1.0 = 100%）。マイク音声のみを対象とする。
  Future<void> setParticipantVolume(
    String userId,
    String deviceId,
    double volume,
  ) async {
    final v = clampParticipantVolume(volume);
    final key = '$userId|$deviceId';
    _volumes[key] = v;
    if (!_deafened) {
      for (final r in _allLkRooms) {
        for (final p in r.remoteParticipants.values) {
          if (_keyForIdentity(p.identity) != key) continue;
          for (final pub in p.audioTrackPublications) {
            if (pub.source == lk.TrackSource.screenShareAudio) continue;
            final t = pub.track;
            if (t == null) continue;
            try {
              await rtc.Helper.setVolume(v, t.mediaStreamTrack);
            } on Object {
              // 非対応のプラットフォーム。
            }
          }
        }
      }
    }
    _rebuildParticipants();
  }

  /// メインステージに表示する配信を選択する（null で未選択に戻す）。
  void setFocusedStream(String? streamId) {
    if (streamId != null &&
        !_state.videoStreams.any((s) => s.streamId == streamId)) {
      return;
    }
    if (_focusedStreamId == streamId) return;
    _focusedStreamId = streamId;
    _emit(
      _state.copyWith(
        focusedStreamId: streamId,
        clearFocusedStreamId: streamId == null,
      ),
    );
  }

  /// 配信 ID に対応する映像トラックを返す（UI の VideoTrackRenderer 用）。
  lk.VideoTrack? videoTrackFor(String streamId) => _videoTracks[streamId];

  /// 保存済みの配信音声設定（音量・ローカルミュート）を復元する。
  ///
  /// 既に購読中の画面共有音声があれば再適用し、参加者一覧にも反映する。
  /// 復元の完了前にユーザーが操作した設定は上書きしない。
  Future<void> restoreStreamAudioPreferences() =>
      _streamAudioRestore ??= _restoreStreamAudioPreferences();

  Future<void> _restoreStreamAudioPreferences() async {
    _streamAudioRestoreStarted = true;
    try {
      final saved = await _streamAudioSettingsStore.load();
      for (final entry in saved.entries) {
        final setting = entry.value;
        // 復元前にユーザーが解除していた場合は、その操作を優先する。
        if (setting.muted && !_streamAudioMutedTouched.contains(entry.key)) {
          _mutedStreamAudios.add(entry.key);
        }
        // 復元前にユーザーが音量を変更していた場合は、その値を優先する。
        if (setting.volume != kDefaultParticipantVolume &&
            !_streamAudioVolumes.containsKey(entry.key)) {
          _streamAudioVolumes[entry.key] = setting.volume;
        }
      }
      // 復元より先に参加・購読していたトラックにも反映する。
      for (final streamId in saved.keys) {
        await _applyStreamAudioToRooms(streamId);
      }
      _rebuildParticipants();
    } finally {
      _streamAudioRestored = true;
      _streamAudioMutedTouched.clear();
      // 復元中に保留したユーザー操作があれば、ここでまとめて保存する。
      if (_streamAudioSavePending) _scheduleStreamAudioSave();
    }
  }

  /// 現在の音量・ローカルミュートを保存用の設定にまとめる。
  ///
  /// 既定値（100%・ミュート解除）のエントリは含めない。
  Map<String, StreamAudioSettings> _streamAudioSettingsSnapshot() {
    final streamIds = <String>{
      ..._streamAudioVolumes.keys,
      ..._mutedStreamAudios,
    };
    final out = <String, StreamAudioSettings>{};
    for (final id in streamIds) {
      final setting = StreamAudioSettings(
        volume: _streamAudioVolumes[id] ?? kDefaultParticipantVolume,
        muted: _mutedStreamAudios.contains(id),
      );
      if (!setting.isDefault) out[id] = setting;
    }
    return out;
  }

  /// 保存を予約する。実行中の保存があれば、その完了後に最新状態を保存し直す。
  ///
  /// スライダーのドラッグなどで連続して呼ばれても、保存の順序が逆転しない。
  /// 復元完了までは保存しない（未復元のエントリを空のスナップショットで
  /// 上書きしてしまわないため）。
  void _scheduleStreamAudioSave() {
    _streamAudioSavePending = true;
    if (_streamAudioRestoreStarted && !_streamAudioRestored) return;
    if (_streamAudioSave != null) return;
    _streamAudioSaveTimer ??= Timer(const Duration(milliseconds: 200), () {
      _streamAudioSaveTimer = null;
      _startStreamAudioSave();
    });
  }

  /// メンバーシップ遅延到着でハッシュ化 ID が解決されたときに、
  /// 配信音声のミュート・音量・操作履歴を正規キーへ移行する。
  @visibleForTesting
  void migrateStreamAudioKeys(Map<String, String> identityMap) {
    if (identityMap.isEmpty) return;
    var streamAudioMigrated = false;
    final migratedStreamIds = <String>{};
    if (_mutedStreamAudios.isNotEmpty) {
      final migrated = <String>{};
      for (final id in _mutedStreamAudios) {
        final next = migrateStreamId(id, identityMap);
        if (next != id) {
          streamAudioMigrated = true;
          migratedStreamIds.add(next);
        }
        migrated.add(next);
      }
      _mutedStreamAudios
        ..clear()
        ..addAll(migrated);
    }
    if (_streamAudioMutedTouched.isNotEmpty) {
      final migrated = <String>{
        for (final id in _streamAudioMutedTouched)
          migrateStreamId(id, identityMap),
      };
      _streamAudioMutedTouched
        ..clear()
        ..addAll(migrated);
    }
    if (_streamAudioVolumes.isNotEmpty) {
      // 挿入順に依存せず、ハッシュ化 ID 側（今回の通話での操作）で正規キー側を上書きする。
      final preserved = <String, double>{};
      final overrides = <String, double>{};
      for (final e in _streamAudioVolumes.entries) {
        final next = migrateStreamId(e.key, identityMap);
        if (next != e.key) {
          streamAudioMigrated = true;
          migratedStreamIds.add(next);
          overrides[next] = e.value;
        } else {
          preserved[e.key] = e.value;
        }
      }
      _streamAudioVolumes
        ..clear()
        ..addAll(preserved)
        ..addAll(overrides);
    }
    // 正規化したキーを保存データにも反映し、購読中のトラックにも再適用する。
    if (streamAudioMigrated) {
      _scheduleStreamAudioSave();
      for (final streamId in migratedStreamIds) {
        unawaited(_applyStreamAudioToRooms(streamId));
      }
    }
  }

  void _startStreamAudioSave() {
    _streamAudioSaveTimer?.cancel();
    _streamAudioSaveTimer = null;
    if (_streamAudioSave != null) return;
    _streamAudioSave = _runStreamAudioSave();
  }

  Future<void> _runStreamAudioSave() async {
    try {
      while (_streamAudioSavePending) {
        _streamAudioSavePending = false;
        await _streamAudioSettingsStore.save(_streamAudioSettingsSnapshot());
      }
    } on Object catch (e) {
      log('voice').warning('配信音声設定の保存に失敗しました', e);
    } finally {
      _streamAudioSave = null;
    }
    // 保存中に新しい変更が来ていたら、改めて保存を予約する。
    if (_streamAudioSavePending) _scheduleStreamAudioSave();
  }

  /// 予約済みの保存をキャンセルして即座に書き込む（退出・終了時用）。
  Future<void> _flushStreamAudioSave() async {
    final restore = _streamAudioRestore;
    if (restore != null) await restore;
    for (;;) {
      _streamAudioSaveTimer?.cancel();
      _streamAudioSaveTimer = null;
      final save = _streamAudioSave;
      if (save != null) {
        await save;
        continue;
      }
      if (!_streamAudioSavePending) break;
      _startStreamAudioSave();
    }
  }

  /// 配信（画面共有）の独立音声トラックのみをローカルミュート／解除する。
  ///
  /// 配信者のマイク音声（`TrackSource.microphone`）には影響しない。
  Future<void> setStreamAudioMuted(String streamId, bool muted) async {
    // 復元が遅れて届いても、この操作を打ち消さないように記録する。
    _streamAudioMutedTouched.add(streamId);
    if (muted) {
      _mutedStreamAudios.add(streamId);
    } else {
      _mutedStreamAudios.remove(streamId);
    }
    _scheduleStreamAudioSave();
    await _applyStreamAudioToRooms(streamId);
    _rebuildParticipants();
  }

  /// 配信（画面共有）の独立音声トラックの再生音量（0.0〜2.0、1.0 = 100%）を設定する。
  ///
  /// 配信者のマイク音声（`TrackSource.microphone`）には影響しない。
  Future<void> setStreamAudioVolume(String streamId, double volume) async {
    _streamAudioVolumes[streamId] = clampParticipantVolume(volume);
    _scheduleStreamAudioSave();
    await _applyStreamAudioToRooms(streamId);
    _rebuildParticipants();
  }

  Future<void> _applyStreamAudioToRooms(String streamId) async {
    final suffix = '|${VoiceVideoSource.screenShare.name}';
    if (!streamId.endsWith(suffix)) return;
    final participantKey = streamId.substring(
      0,
      streamId.length - suffix.length,
    );
    for (final r in _allLkRooms) {
      for (final p in r.remoteParticipants.values) {
        if (_keyForIdentity(p.identity) != participantKey) continue;
        for (final pub in p.audioTrackPublications) {
          if (pub.source != lk.TrackSource.screenShareAudio) continue;
          final t = pub.track;
          if (t != null) {
            await _applyRemoteAudio(p.identity, t, source: pub.source);
          }
        }
      }
    }
  }

  bool _gateOpen() => _settings.inputMode == VoiceInputMode.vad
      ? (_gate.isOpen || _meterUnavailable)
      : _pttPressed;

  /// ミュート・VAD・PTT を送信トラックに反映する。
  Future<void> _applyTransmit() async {
    final effectiveMuted = _selfMuted || _deafened;
    final gateOpen = _gateOpen();
    final track = _micTrack;
    if (track != null) {
      try {
        if (effectiveMuted) {
          if (!track.muted) await track.mute();
        } else {
          if (track.muted) {
            await track.unmute();
            if (_state.e2ee) await _applyOwnKeyIndex();
          }
          track.mediaStreamTrack.enabled = gateOpen;
        }
      } on Object catch (e) {
        // トラックが破棄された直後など。
        log('voice').fine('送信トラックの更新をスキップ: $e');
      }
    }
    final transmitting =
        track != null &&
        _state.status != VoiceConnectionStatus.disconnected &&
        !effectiveMuted &&
        gateOpen;
    if (transmitting != _state.transmitting) {
      log('voice').fine(
        '送信状態変更: transmitting=$transmitting mode=${_settings.inputMode.name} '
        'gateOpen=$gateOpen muted=$effectiveMuted',
      );
      _emit(_state.copyWith(transmitting: transmitting));
      _rebuildParticipants();
    }
  }

  // ===================================================================
  // 設定
  // ===================================================================

  MvAudioCaptureOptions _captureOptions() =>
      buildAudioCaptureOptions(_settings);

  bool _updatingSettings = false;
  AudioSettings? _pendingSettings;

  /// 設定を反映する（保存は呼び出し側で AudioSettingsStore を使う）。
  ///
  /// 連続呼び出し（スライダーのドラッグ等）による `restartTrack` やメーター再起動の
  /// 並行競合を防ぐため、実行中は最新の設定を保留して直列に適用する。
  Future<void> updateSettings(AudioSettings next) async {
    _pendingSettings = next;
    if (_updatingSettings) return;
    _updatingSettings = true;
    try {
      while (_pendingSettings != null) {
        final target = _pendingSettings!;
        _pendingSettings = null;
        await _applySettings(target);
      }
    } finally {
      _updatingSettings = false;
    }
  }

  Future<void> _applySettings(AudioSettings next) async {
    final prev = _settings;
    final prevOpts = buildAudioCaptureOptions(prev);
    final nextOpts = buildAudioCaptureOptions(next);
    _settings = next;
    _gate.thresholdDb = next.vadThresholdDb;
    final gainChanged = prev.inputGainDb != next.inputGainDb;
    final capturerModeSwitched =
        prevOpts.usesCustomCapturer != nextOpts.usesCustomCapturer;
    final captureChanged =
        prev.inputDeviceId != next.inputDeviceId ||
        prev.noiseSuppressionMode != next.noiseSuppressionMode ||
        prev.echoCancellation != next.echoCancellation ||
        prev.autoGainControl != next.autoGainControl ||
        capturerModeSwitched;
    if (captureChanged) {
      final lkRoom = _lkRoom;
      final inputId = next.inputDeviceId;
      if (lkRoom != null && inputId != null) {
        final dev = await _findDevice(inputId, input: true);
        if (dev != null) await lkRoom.setAudioInputDevice(dev);
      }
      final track = _micTrack;
      if (track != null && !track.muted) {
        try {
          await track.restartTrack(nextOpts);
          if (identical(_micTrack, track)) {
            // 新トラックは enabled=true で開始されるため、ゲート状態を即時反映して音漏れを防ぐ。
            track.mediaStreamTrack.enabled = !(_selfMuted || _deafened) && _gateOpen();
            if (_state.e2ee) await _applyOwnKeyIndex();
          }
        } on Object catch (e) {
          // 失敗したら次のミュート解除で新しい設定が使われる。
          log('voice').warning('マイクトラックの再起動に失敗しました', e);
        }
      } else if (track != null) {
        track.currentOptions = nextOpts;
      }
      await _restartMeter();
    } else if (gainChanged && nextOpts.usesCustomCapturer) {
      // ミュート解除時の restartTrack で旧ゲインへ巻き戻らないよう currentOptions も同期する。
      _micTrack?.currentOptions = nextOpts;
      // カスタムキャプチャ稼働中ならトラック再起動なしでリアルタイムにゲインを反映。
      await rtc.Helper.setMicInputGain(nextOpts.inputGainDb);
    }
    if (prev.outputDeviceId != next.outputDeviceId) {
      final outId = next.outputDeviceId;
      final dev = outId == null ? null : await _findDevice(outId, input: false);
      if (dev != null) {
        final rooms = _allLkRooms.toList();
        if (rooms.isNotEmpty) {
          for (final r in rooms) {
            await r.setAudioOutputDevice(dev);
          }
        } else {
          await lk.Hardware.instance.selectAudioOutput(dev);
        }
      }
    }
    if (prev.inputMode != next.inputMode) {
      _gate.reset();
      _emit(_state.copyWith(inputMode: next.inputMode));
    }
    await _applyTransmit();
    await _updateMeter();
  }

  Future<lk.MediaDevice?> _findDevice(String id, {required bool input}) async {
    if (!audioBackendAvailable) return null;
    final list = input
        ? await lk.Hardware.instance.audioInputs()
        : await lk.Hardware.instance.audioOutputs();
    for (final d in list) {
      if (d.deviceId == id) return d;
    }
    return null;
  }

  /// 入出力デバイスの一覧。
  Future<List<VoiceAudioDevice>> listAudioDevices() async {
    if (!audioBackendAvailable) return const [];
    final all = await lk.Hardware.instance.enumerateDevices();
    return [
      for (final d in all)
        if (d.kind == 'audioinput' || d.kind == 'audiooutput')
          VoiceAudioDevice(
            id: d.deviceId,
            label: d.label,
            isInput: d.kind == 'audioinput',
          ),
    ];
  }

  /// デバイスの抜き差し。
  Stream<void> get audioDevicesChanged => audioBackendAvailable
      ? lk.Hardware.instance.onDeviceChange.stream.map((_) {})
      : const Stream<void>.empty();

  // ===================================================================
  // 入力レベル（マイクテスト・VAD）
  // ===================================================================

  /// 設定画面のマイクテストを始める（通話していなくても使える）。
  Future<void> startMicTest() async {
    if (!audioBackendAvailable) return;
    _micTest = true;
    await _updateMeter();
  }

  Future<void> stopMicTest() async {
    _micTest = false;
    await _updateMeter();
  }

  bool get _meterNeeded {
    if (_micTest) return true;
    final inCall = _micTrack != null;
    return inCall && !_selfMuted && !_deafened;
  }

  Future<void> _updateMeter() async {
    if (_meterNeeded) {
      if (_meter == null) await _startMeter();
    } else {
      await _stopMeter();
    }
  }

  Future<void> _restartMeter() async {
    if (_meter == null) return;
    await _stopMeter();
    await _updateMeter();
  }

  Future<void> _startMeter() async {
    final meter = _MicLevelMeter(buildMeterCaptureOptions(_settings), _onLevel);
    _meter = meter;
    _meterWatchdog?.cancel();
    _meterStalled = false;
    await _setKeepRecording(true);
    if (!identical(_meter, meter)) return;
    try {
      await meter.start();
    } on Object {
      if (identical(_meter, meter)) _meter = null;
      _setMeterUnavailable(true);
      return;
    }
    if (!identical(_meter, meter)) {
      await meter.stop();
      return;
    }
    // フレームが一定時間届かなければ、この環境ではメーターが使えないとみなす。
    // 届いたあとで途絶えた場合も同じ（ゲートが閉じたまま開かなくなるのを防ぐ）。
    final startedMs = DateTime.now().millisecondsSinceEpoch;
    _meterWatchdog = Timer.periodic(const Duration(milliseconds: 500), (timer) {
      if (!identical(_meter, meter)) {
        timer.cancel();
        return;
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      if (!meter.receivedFrame) {
        if (now - startedMs >= kMeterStallTimeoutMs) _setMeterUnavailable(true);
        return;
      }
      if (!_meterStalled &&
          meterStalled(lastFrameMs: meter.lastFrameMs, nowMs: now)) {
        _meterStalled = true;
        log('voice').warning('入力レベルが途絶えたため、入力感度の判定をやめて常に送信します');
        _setMeterUnavailable(true);
      }
    });
  }

  /// Android: メーターを動かしている間は録音を止めないよう WebRTC に頼む。
  Future<void> _setKeepRecording(bool keep) async {
    if (!Platform.isAndroid || _keepingRecording == keep) return;
    _keepingRecording = keep;
    await setAndroidKeepRecording(keep);
  }

  Future<void> _stopMeter() async {
    _meterWatchdog?.cancel();
    _meterWatchdog = null;
    final m = _meter;
    _meter = null;
    _lastLevelDb = kSilenceDb;
    _meterStalled = false;
    await m?.stop();
    // 新しいメーターがすぐ作られていれば、録音の要求はそのまま続ける。
    if (_meter == null) await _setKeepRecording(false);
  }

  void _setMeterUnavailable(bool v) {
    if (_meterUnavailable == v) return;
    _meterUnavailable = v;
    unawaited(_applyTransmit());
  }

  int _lastLevelEmitMs = 0;
  int _lastSpeakingRebuildMs = 0;

  void _onLevel(double db) {
    final wasAbove = _lastLevelDb >= _settings.vadThresholdDb;
    _lastLevelDb = db;
    final isAbove = db >= _settings.vadThresholdDb;
    if (_meterUnavailable && !_meterStalled) _setMeterUnavailable(false);
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastLevelEmitMs >= 50 && !_level.isClosed) {
      _lastLevelEmitMs = now;
      _level.add(db);
    }
    if (_gate.feed(db, now)) {
      unawaited(_applyTransmit());
    } else if (_state.transmitting &&
        wasAbove != isAbove &&
        now - _lastSpeakingRebuildMs >= 80) {
      _lastSpeakingRebuildMs = now;
      _rebuildParticipants();
    }
  }

  Future<void> dispose() async {
    _generation++;
    await _sessionsSub?.cancel();
    await _roomMemberSub?.cancel();
    // teardown の待ち時間で終了タイムアウトに巻き込まれないよう、先に書き切る。
    await _flushStreamAudioSave();
    await _teardown(sendLeave: true);
    _micTest = false;
    await _stopMeter();
    if (_ownsSessions) await sessions.dispose();
    await _stateController.close();
    await _roomChanged.close();
    await _level.close();
    if (_ownsHttp) _http.close();
  }
}

class _JoinCancelled implements Exception {
  const _JoinCancelled();
}

/// Multi-SFU で他参加者の音声を受信するためだけの追加 SFU 接続。
class _SubscriberSfu {
  _SubscriberSfu({required this.target});

  RtcSubscriberTarget target;
  String get key => target.key;
  lk.Room? room;
  lk.EventsListener<lk.RoomEvent>? listener;
  MatrixKeyProvider? keyProvider;
  Timer? retryTimer;
  int retryCount = 0;
  int attempt = 0;
  bool connecting = false;
  bool disposed = false;
}

/// 送信には使わないメーター専用のマイクトラック。
class _MicLevelMeter {
  _MicLevelMeter(this.options, this.onLevel);

  final lk.AudioCaptureOptions options;
  final void Function(double db) onLevel;
  lk.LocalAudioTrack? _track;
  lk.CancelListenFunc? _cancel;
  bool receivedFrame = false;

  /// 最後にフレームが届いた時刻（ms）。
  int? lastFrameMs;
  bool _stopped = false;

  Future<void> start() async {
    final track = await lk.LocalAudioTrack.create(options);
    if (_stopped) {
      await track.stop();
      return;
    }
    _track = track;
    await track.start();
    _cancel = track.addAudioRenderer(
      options: const lk.AudioRendererOptions(
        sampleRate: 16000,
        channels: 1,
        format: lk.AudioFormat.Int16,
      ),
      onFrame: (frame) {
        if (_stopped) return;
        receivedFrame = true;
        lastFrameMs = DateTime.now().millisecondsSinceEpoch;
        onLevel(
          frame.format == lk.AudioFormat.Float32
              ? float32RmsDb(frame.data)
              : pcm16RmsDb(frame.data),
        );
      },
    );
  }

  Future<void> stop() async {
    _stopped = true;
    try {
      await _cancel?.call();
    } on Object {
      // 既に止まっている。
    }
    _cancel = null;
    try {
      await _track?.stop();
    } on Object {
      // 既に止まっている。
    }
    _track = null;
  }
}
