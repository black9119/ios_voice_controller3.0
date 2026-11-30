import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:zego_express_engine/zego_express_engine.dart';

import 'globals.dart';

/// Zego 语音房 + A/B 端信令
///
/// 信令统一走房间附加信息（key = call_signal）。
/// 语音走真实的「推流 + 拉流」：只 loginRoom 是不会有声音的，
/// 必须 startPublishingStream 发自己的麦克风，并 startPlayingStream 拉对方的流。
class ZegoService {
  static final ZegoService _instance = ZegoService._internal();
  factory ZegoService() => _instance;
  ZegoService._internal();

  static const String _signalKey = 'call_signal';

  bool _initialized = false;
  String _userId = '';
  String _streamId = '';
  bool _publishing = false;

  /// 正在拉取的远端流，避免重复开拉
  final Set<String> _playingStreams = <String>{};

  /// 收到 B 端发来的指令（忙音 / 空号）
  void Function(String action)? onCommandReceived;

  /// 收到任意信令：invite / accept / start_timer / hangup / command
  void Function(Map<String, dynamic> data)? onSignalReceived;

  /// 推流状态（调试用：state=2 且 errorCode=0 才算真正推上去了）
  void Function(String streamId, ZegoPublisherState state, int errorCode)?
      onPublishState;

  /// 拉流状态（调试用）
  void Function(String streamId, ZegoPlayerState state, int errorCode)?
      onPlayState;

  bool get isPublishing => _publishing;

  Future<void> init() async {
    if (_initialized) return;
    final ZegoEngineProfile profile = ZegoEngineProfile(
      Globals.zegoAppId,
      ZegoScenario.Default,
      appSign: Globals.zegoAppSign,
    );
    await ZegoExpressEngine.createEngineWithProfile(profile);
    _initialized = true;

    // 静态回调：必须通过类名赋值，且要在引擎创建之后注册
    ZegoExpressEngine.onRoomExtraInfoUpdate = _onRoomExtraInfoUpdate;
    ZegoExpressEngine.onRoomStreamUpdate = _onRoomStreamUpdate;
    ZegoExpressEngine.onPublisherStateUpdate = _onPublisherStateUpdate;
    ZegoExpressEngine.onPlayerStateUpdate = _onPlayerStateUpdate;
  }

  /// 房间附加信息变更（信令）
  ///
  /// 不能在 Zego 的原生回调里同步再调 Zego API（重入原生 SDK 会闪退），
  /// 所以先把数据抄成纯 Dart 值，退出回调栈后再处理。
  static void _onRoomExtraInfoUpdate(
    String roomID,
    List<ZegoRoomExtraInfo> infoList,
  ) {
    final List<Map<String, String>> items = <Map<String, String>>[];
    for (final ZegoRoomExtraInfo info in infoList) {
      if (info.key != _signalKey) continue;
      items.add(<String, String>{'value': info.value});
    }
    if (items.isEmpty) return;
    Future<void>.microtask(() {
      for (final Map<String, String> item in items) {
        final Map<String, dynamic>? data =
            _instance._decode(item['value'] ?? '');
        if (data == null) continue;
        // 忽略自己发的信令
        if ((data['from'] ?? '').toString() == _instance._userId) continue;
        if (data['type'] == 'command') {
          _instance.onCommandReceived?.call((data['action'] ?? '').toString());
        }
        _instance.onSignalReceived?.call(data);
      }
    });
  }

  /// 房间内有人开始 / 停止发流
  ///
  /// 同样要退出回调栈再拉流，不能在上游回调里同步调用 startPlayingStream。
  static void _onRoomStreamUpdate(
    String roomID,
    ZegoUpdateType updateType,
    List<ZegoStream> streamList,
    Map<String, dynamic> extendedData,
  ) {
    final List<Map<String, String>> items = <Map<String, String>>[];
    for (final ZegoStream stream in streamList) {
      items.add(<String, String>{
        'streamID': stream.streamID,
        'userID': stream.user.userID,
      });
    }
    if (items.isEmpty) return;
    final bool isAdd = updateType == ZegoUpdateType.Add;
    Future<void>.microtask(() {
      for (final Map<String, String> item in items) {
        final String streamId = item['streamID'] ?? '';
        if (streamId.isEmpty) continue;
        // 不拉自己的流
        if ((item['userID'] ?? '') == _instance._userId) continue;
        if (isAdd) {
          _instance._play(streamId);
        } else {
          _instance._stopPlay(streamId);
        }
      }
    });
  }

  static void _onPublisherStateUpdate(
    String streamID,
    ZegoPublisherState state,
    int errorCode,
    Map<String, dynamic> extendedData,
  ) {
    debugPrint('[Zego] 推流状态 stream=$streamID state=$state error=$errorCode');
    _instance.onPublishState?.call(streamID, state, errorCode);
  }

  static void _onPlayerStateUpdate(
    String streamID,
    ZegoPlayerState state,
    int errorCode,
    Map<String, dynamic> extendedData,
  ) {
    debugPrint('[Zego] 拉流状态 stream=$streamID state=$state error=$errorCode');
    _instance.onPlayState?.call(streamID, state, errorCode);
  }

  Future<void> _play(String streamId) async {
    if (streamId.isEmpty) return;
    if (_playingStreams.contains(streamId)) return;
    _playingStreams.add(streamId);
    try {
      // 让上游回调彻底返回，再拉流
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // 不传 canvas：只放音频，不建视频视图
      await ZegoExpressEngine.instance.startPlayingStream(streamId);
      debugPrint('[Zego] 开始拉流 $streamId');
    } catch (e) {
      _playingStreams.remove(streamId);
      debugPrint('[Zego] 拉流失败 $streamId: $e');
    }
  }

  Future<void> _stopPlay(String streamId) async {
    if (!_playingStreams.remove(streamId)) return;
    try {
      await ZegoExpressEngine.instance.stopPlayingStream(streamId);
      debugPrint('[Zego] 停止拉流 $streamId');
    } catch (e) {
      debugPrint('[Zego] 停止拉流失败 $streamId: $e');
    }
  }

  Future<void> loginRoom(String userId) async {
    await init();
    _userId = userId;
    final ZegoUser user = ZegoUser.id(userId);
    final ZegoRoomConfig config = ZegoRoomConfig.defaultConfig();
    await ZegoExpressEngine.instance.loginRoom(
      Globals.zegoRoomId,
      user,
      config: config,
    );
  }

  /// 接听后调用：开始推本地麦克风流
  ///
  /// 麦克风采集放到推流这一刻才开，避开登录房间阶段就抢占音频会话；
  /// 并先等上游回调彻底返回，避免在 Zego 回调里重入原生 SDK。
  Future<void> startPublish() async {
    if (_publishing || _userId.isEmpty) return;
    final String streamId = '${Globals.zegoRoomId}_$_userId';
    _streamId = streamId;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (_publishing || _userId.isEmpty) return;
      await ZegoExpressEngine.instance.enableAudioCaptureDevice(true);
      await ZegoExpressEngine.instance.muteMicrophone(false);
      await ZegoExpressEngine.instance.startPublishingStream(streamId);
      _publishing = true;
      debugPrint('[Zego] 开始推流 $streamId');
    } catch (e) {
      _publishing = false;
      debugPrint('[Zego] 推流失败: $e');
    }
  }

  Future<void> stopPublish() async {
    if (!_publishing) return;
    _publishing = false;
    try {
      await ZegoExpressEngine.instance.stopPublishingStream();
      debugPrint('[Zego] 停止推流 $_streamId');
    } catch (e) {
      debugPrint('[Zego] 停止推流失败: $e');
    }
  }

  Future<void> send(Map<String, dynamic> data) async {
    final Map<String, dynamic> payload = Map<String, dynamic>.from(data);
    payload['id'] = DateTime.now().microsecondsSinceEpoch.toString();
    payload['from'] = _userId;
    await ZegoExpressEngine.instance.setRoomExtraInfo(
      Globals.zegoRoomId,
      _signalKey,
      jsonEncode(payload),
    );
  }

  /// 兼容旧代码：只发 command
  Future<void> sendCommand(String action) async {
    await send(<String, dynamic>{'type': 'command', 'action': action});
  }

  Future<void> logoutRoom() async {
    if (_userId.isEmpty) return;
    await stopPublish();
    for (final String id in _playingStreams.toList()) {
      await _stopPlay(id);
    }
    _userId = '';
    try {
      await ZegoExpressEngine.instance.logoutRoom(Globals.zegoRoomId);
    } catch (e) {
      debugPrint('[Zego] 退出房间失败: $e');
    }
  }

  Map<String, dynamic>? _decode(String value) {
    try {
      final dynamic decoded = jsonDecode(value);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } catch (_) {
      return null;
    }
  }
}
