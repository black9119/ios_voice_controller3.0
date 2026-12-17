import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:rb_voice/rb_voice.dart';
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

  /// v19 自检用：接听后先跑这么多秒「原声」（完全不启本机引擎），到点再切变声链路。
  /// 目的：在同一通电话里做 A/B 对照，一次就能证明「本机引擎在跑 → 收不到对方」。
  /// 改回 0 即恢复「接听即变声」的正常行为。
  static const int voiceDeferSeconds = 0;

  /// 当前所处阶段，会打进声浪日志，方便事后按时间切片对照
  static String diagStage = '未开始';

  bool _initialized = false;
  String _userId = '';
  String _streamId = '';
  bool _publishing = false;

  /// 2.0 原生变声是否已接管采集
  bool _customCapture = false;

  /// v20：变声挂在 Zego 自身的采集回调上（本机不再自建音频 IO）
  bool _inlineCapture = false;
  int _nativeSampleRate = 48000;
  int _pcmCount = 0;

  /// 当前变声设置（只在推流时才会真正生效，所以要先记住，推流后补设）
  ZegoVoiceChangerPreset? _voicePreset;
  double? _voicePitch;

  /// 正在拉取的远端流，避免重复开拉
  final Set<String> _playingStreams = <String>{};
  bool _roomJoined = false; // 是否真的在房间里，loginRoom 幂等判断用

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

  /// 这一通是否已经在跑原生采集（WSOLA 变声链路）。
  /// 界面据此判断：通话中手动切预设时，能不能当场生效。
  bool get isNativeCaptureOn => _customCapture;

  /// 变声链路没起来时的原因（非空表示这一通实际是原声）。
  /// 以前只在 debugPrint 里打，界面上完全看不出来，用户会以为「变声没效果」。
  String? voiceFallbackReason;

  Future<void> init() async {
    if (_initialized) return;
    final ZegoEngineProfile profile = ZegoEngineProfile(
      Globals.zegoAppId,
      ZegoScenario.Communication,
      appSign: Globals.zegoAppSign,
    );
    await ZegoExpressEngine.createEngineWithProfile(profile);

    // 静态回调必须紧跟着 createEngine 注册，并且绝对不能排在"调音频参数"后面：
    // _tuneAudio() 里全是各平台/版本支持度不一的 Zego API，任何一个抛异常，
    // 原来的写法会带着 _initialized=true 半途退出——回调再也不会注册，
    // 于是 onRoomStreamUpdate 永远不来，两端都拉不到流，表现为
    // 「整个 App 一次都没声音，只有重启才能恢复」，而且日志里看不出原因。
    ZegoExpressEngine.onRoomExtraInfoUpdate = _onRoomExtraInfoUpdate;
    ZegoExpressEngine.onRoomStreamUpdate = _onRoomStreamUpdate;
    ZegoExpressEngine.onPublisherStateUpdate = _onPublisherStateUpdate;
    ZegoExpressEngine.onPlayerStateUpdate = _onPlayerStateUpdate;
    ZegoExpressEngine.onPlayerRecvAudioFirstFrame = _onPlayerRecvAudioFirstFrame;

    // 音频参数调优失败不该拦住房登录/通话，只记录
    try {
      await _tuneAudio();
    } catch (e) {
      debugPrint('[Zego] 音频参数调优失败（继续）: $e');
      RbVoice.instance.logf('Zego 音频参数调优失败（继续）: $e');
    }
    // 放在最后：中途任何一步抛异常，下次进来还能重新走完整个初始化
    _initialized = true;
  }

  /// 真正收到对方第一帧音频才会回调。
  /// 「拉流 Playing 但一句话都没有」时，这一行有没有，直接决定问题在发端还是收端。
  static void _onPlayerRecvAudioFirstFrame(String streamID) {
    RbVoice.instance.logf('Zego 收到对方第一帧音频 stream=$streamID');
    RbVoice.instance.logSession('收到对方音频');
  }

  /// 通话音频参数：3A + 语音码率 + 听筒路由
  ///
  /// 杂音/回音的根子通常在这几处：没走系统回声消除的通话模式、
  /// 码率给太高（把底噪一起送出去）、走扬声器让对方声音又被自己的麦克风收回去。
  Future<void> _tuneAudio() async {
    final ZegoExpressEngine engine = ZegoExpressEngine.instance;
    try {
      // 通话模式：开启系统级回声消除，音量走通话音量
      await engine.setAudioDeviceMode(ZegoAudioDeviceMode.Communication);

      // 3A：回声消除 + 自动增益 + 噪声抑制
      await engine.enableAEC(true);
      await engine.setAECMode(ZegoAECMode.Aggressive);
      await engine.enableANS(true);
      await engine.setANSMode(ZegoANSMode.Medium);
      await engine.enableTransientANS(true);
      await engine.enableAGC(true);

      // 语音流：128kbps 单声道。
      // 48kbps 那档会把 4kHz 以上几乎全砍掉，变声后的女声一听就"闷、像对讲机"，
      // 这是上一版"变声极差"的一半原因（另一半是双端外放的回声）。
      await engine.setAudioConfig(
        ZegoAudioConfig.preset(ZegoAudioConfigPreset.HighQuality),
      );
      debugPrint('[Zego] 音频参数已调优（通话模式 + 3A + 128kbps）');
    } catch (e) {
      debugPrint('[Zego] 音频参数设置失败: $e');
    }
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
    // 真机上 debugPrint 只进控制台，拉不到；这条是判断「B 到底有没有收到 A 的流」的唯一凭据
    final String desc = items
        .map((Map<String, String> e) => '${e['userID']}:${e['streamID']}')
        .join(', ');
    RbVoice.instance.logf(
        'Zego 房间流变更 room=$roomID add=$isAdd 共${items.length}条 [$desc] 我=${_instance._userId}');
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
    RbVoice.instance.logf('Zego 推流状态 stream=$streamID state=$state error=$errorCode');
    _instance.onPublishState?.call(streamID, state, errorCode);
  }

  /// 远端声浪：0 = 收到的是静音，>0 = 对方真的在说话。
  /// 「听不到对方」到底是链路没数据还是播放没出声，这条能直接分开。
  static void _startLevelMonitor() {
    if (_levelOn) return;
    _levelOn = true;
    try {
      ZegoExpressEngine.onRemoteSoundLevelUpdate = (Map<String, double> levels) {
        if (levels.isEmpty) return;
        final MapEntry<String, double> kv = levels.entries.first;
        final int now = DateTime.now().millisecondsSinceEpoch;
        // 全程 0 就说明对方根本没在发声音，别在自己这边白折腾
        if (kv.value <= 0.01) {
          if (_silentSince == 0) _silentSince = now;
          if (now - _silentSince > 8000 && now - _lastSilentWarn > 15000) {
            _lastSilentWarn = now;
            RbVoice.instance.logf(
                '[阶段=$diagStage] 对方流持续静音 ${((now - _silentSince) / 1000).toStringAsFixed(0)}s：'
                '问题在对方发送端（麦克风权限/静音键/对方 App 采集没起来），不是本机播放');
          }
        } else {
          _silentSince = 0;
        }
        if (now - _lastLevelLog < 2000) return;
        _lastLevelLog = now;
        RbVoice.instance.logf(
            '[阶段=$diagStage] 右侧声浪 ${kv.key}=${kv.value.toStringAsFixed(1)}（0 表示收到的是静音）');
      };
      // 上行声浪：本机采集/推出去的能量。这一条是判断"到底谁没出声"的关键：
      // 右侧=0 且自己上行也=0 → 两边都没发；右侧=0 但自己上行>0 → 对方接收侧的问题。
      ZegoExpressEngine.onCapturedSoundLevelUpdate = (double level) {
        final int now = DateTime.now().millisecondsSinceEpoch;
        if (now - _lastCapLog < 2000) return;
        _lastCapLog = now;
        RbVoice.instance.logf(
            '[阶段=$diagStage] 上行声浪 ${level.toStringAsFixed(1)}（0 表示本机没采集到声音/没推出去）');
      };
      ZegoExpressEngine.instance
          .startSoundLevelMonitor(config: ZegoSoundLevelConfig(200, false));
      RbVoice.instance.logf('Zego 声浪监测已开启');
    } catch (e) {
      RbVoice.instance.logf('声浪监测启动失败: $e');
    }
  }

  static void _onPlayerStateUpdate(
    String streamID,
    ZegoPlayerState state,
    int errorCode,
    Map<String, dynamic> extendedData,
  ) {
    debugPrint('[Zego] 拉流状态 stream=$streamID state=$state error=$errorCode');
    RbVoice.instance.logf('Zego 拉流状态 stream=$streamID state=$state error=$errorCode');
    _instance.onPlayState?.call(streamID, state, errorCode);
  }

  static bool _levelOn = false;
  static int _lastLevelLog = 0;
  static int _lastCapLog = 0;
  static int _silentSince = 0;
  static int _lastSilentWarn = 0;

  Future<void> _play(String streamId) async {
    if (streamId.isEmpty) return;
    if (_playingStreams.contains(streamId)) return;
    _playingStreams.add(streamId);
    try {
      // 让上游回调彻底返回，再拉流
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // 不传 canvas：只放音频，不建视频视图
      await ZegoExpressEngine.instance.startPlayingStream(streamId);
      _startLevelMonitor();
      // 走听筒了，音量给满（听筒比扬声器轻 10dB 以上，80 会嫌小）
      await ZegoExpressEngine.instance.setPlayVolume(streamId, 100);
      debugPrint('[Zego] 开始拉流 $streamId');
      RbVoice.instance.logf('Zego 开始拉流 $streamId');
    } catch (e) {
      _playingStreams.remove(streamId);
      debugPrint('[Zego] 拉流失败 $streamId: $e');
      RbVoice.instance.logf('Zego 拉流失败 $streamId: $e');
    }
  }

  Future<void> _stopPlay(String streamId) async {
    if (!_playingStreams.remove(streamId)) return;
    try {
      await ZegoExpressEngine.instance.stopPlayingStream(streamId);
      debugPrint('[Zego] 停止拉流 $streamId');
      RbVoice.instance.logf('Zego 停止拉流 $streamId');
    } catch (e) {
      debugPrint('[Zego] 停止拉流失败 $streamId: $e');
    }
  }

  Future<void> loginRoom(String userId) async {
    await init();
    // 幂等：同一房间重复 loginRoom 会被 SDK 当成"先退再登"，正在推/拉的流
    // 会被掐断。页面重建、二次进入通话页都会走到这里，所以在这里挡住。
    if (_userId == userId && _roomJoined) {
      debugPrint('[Zego] 已在房间 $_userId，跳过重复登录');
      return;
    }
    if (_roomJoined) {
      // 换身份（同一台机切 A/B）时先干净退出，避免两套身份互相踢
      await logoutRoom();
    }
    _userId = userId;
    final ZegoUser user = ZegoUser.id(userId);
    final ZegoRoomConfig config = ZegoRoomConfig.defaultConfig();
    await ZegoExpressEngine.instance.loginRoom(
      Globals.zegoRoomId,
      user,
      config: config,
    );
    _roomJoined = true;
    RbVoice.instance
        .logf('Zego 已登录房间=${Globals.zegoRoomId} 我=$userId 我的流=${Globals.zegoRoomId}_$userId');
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
      // 铃声用 audioplayers 播过，音频会话可能停在「播放」态，
      // 这里重新锁回听筒 + 通话模式，保证硬件回声消除生效
      // v21：改回听筒。双端外放时，各自喇叭放出来的声音被自己的麦克风收回去，
      // A 听到的是「B 的变声 + 变声的回声」，听起来就是"极差"。
      // 听筒 + VoiceChat 自带硬件 AEC，是通话的正确形态；要外放由界面按钮手动切。
      // v22：蓝牙耳机连着的时候不要调这个 —— 一调就把路由从蓝牙抢回听筒，
      // 用户明明插着耳机却从手机听筒出声。
      bool bt = false;
      try {
        final Map<String, dynamic> info =
            await RbVoice.instance.audioInfo();
        final String route = (info['route'] ?? '').toString();
        bt = route.toLowerCase().contains('bluetooth');
        RbVoice.instance.logf('Zego: 当前路由=$route 蓝牙=$bt');
      } catch (_) {}
      if (bt) {
        RbVoice.instance.logf('Zego: 蓝牙耳机在，保持系统路由不干预');
      } else {
        await setSpeaker(Globals.speakerOn);
        RbVoice.instance.logf(
            'Zego: 通话路由=${Globals.speakerOn ? "免提(扬声器)" : "听筒"}（按界面按钮状态）');
      }
      // 耳机（蓝牙/有线）场景回声本来就很小，AEC 再用 Aggressive 会连自己的字一起咬掉，
      // 变声后听起来"缺字、发虚"；免提/手机贴脸才需要 Aggressive。
      try {
        final Map<String, dynamic> info = await RbVoice.instance.audioInfo();
        final String r = (info['route'] ?? '').toString().toLowerCase();
        final bool headset = bt ||
            r.contains('headset') ||
            r.contains('headphone') ||
            r.contains('lineout');
        await ZegoExpressEngine.instance
            .setAECMode(headset ? ZegoAECMode.Soft : ZegoAECMode.Aggressive);
        RbVoice.instance.logf(
            '回声消除=${headset ? "Soft(耳机)" : "Aggressive(手机/免提)"} 路由=$r');
      } catch (_) {}
      // 路由可能晚一两秒才定下来（蓝牙还在握手），补一次复核
      Future<void>.delayed(const Duration(milliseconds: 2000), () async {
        try {
          final Map<String, dynamic> info2 =
              await RbVoice.instance.audioInfo();
          final String r2 = (info2['route'] ?? '').toString().toLowerCase();
          final bool hs = r2.contains('bluetooth') ||
              r2.contains('headset') ||
              r2.contains('headphone') ||
              r2.contains('lineout');
          await ZegoExpressEngine.instance
              .setAECMode(hs ? ZegoAECMode.Soft : ZegoAECMode.Aggressive);
          RbVoice.instance.logf(
              '回声消除复核=${hs ? "Soft(耳机)" : "Aggressive(手机/免提)"} 路由=$r2');
        } catch (_) {}
      });
      await ZegoExpressEngine.instance
          .setAudioDeviceMode(ZegoAudioDeviceMode.Communication);
      RbVoice.instance.logf('Zego: 已设 Communication 模式');
      try {
        final Map<String, dynamic> info = await RbVoice.instance.audioInfo();
        final bool muted = await ZegoExpressEngine.instance.isMicrophoneMuted();
        RbVoice.instance.logf(
            '音频快照 权限=${info['perm']}(0未决 1拒绝 2允许) 会话=${info['category']}/${info['mode']} '
            '会话率=${info['sessionRate']} 路由=${info['route']} 音量=${info['volume']} '
            '引擎=${info['engineRunning']} 引擎率=${info['engineRate']} '
            '模型=${info['voiceReady']} 麦克风静音=$muted');
      } catch (e) {
        RbVoice.instance.logf('音频快照失败: $e');
      }
      _startLevelMonitor();
      // v19 自检：开了变声开关也先按住，前 N 秒走原声，到点再切（见下面的延时任务）
      final bool deferVoice = Globals.useNativeVoice && voiceDeferSeconds > 0;
      if (Globals.useNativeVoice && !deferVoice) {
        // 2.0：自定义采集。enableCustomAudioIO 必须在 startPublishingStream 之前
        await _startNativeCapture();
      } else {
        // 关掉变声开关的分支：必须把采集源显式切回系统麦克风。
        // 上一通如果是自定义采集，这里不切回来就会一直停在 Custom，
        // 但已经没人往 Zego 送 PCM 了 —— 结果就是两端都听不到。
        await ZegoExpressEngine.instance
            .setAudioSource(ZegoAudioSourceType.Microphone);
        await ZegoExpressEngine.instance.enableAudioCaptureDevice(true);
        await ZegoExpressEngine.instance.muteMicrophone(false);
        diagStage = '原声(引擎关)';
        if (!Globals.useNativeVoice) {
          RbVoice.instance.logf('Zego: 采集源=Microphone（系统麦），静音=false');
        }
      }
      // 关键：新一通电话一定重新拉流。流 id 是固定的 <room>_<user>，
      // 上一通若异常收尾（对端杀进程、断网、来电直接挂断）没走到 logoutRoom，
      // _playingStreams 里还留着同一个 id，_play 的幂等判断就会直接 return，
      // 表现为「第二通电话 B 完全听不到 A」，而日志里却是一切正常。
      // 这里在推流前把登记和 SDK 侧会话一起清干净。
      if (_playingStreams.isNotEmpty) {
        RbVoice.instance
            .logf('Zego: 清掉上一通残留的拉流登记 [${_playingStreams.join(',')}]');
        for (final String stale in _playingStreams.toList()) {
          try {
            await ZegoExpressEngine.instance.stopPlayingStream(stale);
          } catch (_) {}
        }
        _playingStreams.clear();
      }
      RbVoice.instance.logf('Zego: 准备 startPublishingStream $streamId');
      await ZegoExpressEngine.instance.startPublishingStream(streamId);
      _publishing = true;
      RbVoice.instance.logf('Zego: 推流已开始 $streamId');
      // Zego 在起播放/推流那一瞬间会自己配一次音频会话，很容易把我们刚设好的
      // PlayAndRecord 顶成 SoloAmbient（A 端 iOS 12 就是这样，接起后 1 秒整个
      // 变成 SoloAmbient，采集和输出同时死）。这里在几个关键节点各校正一次，
      // 次数少、间隔开，不会和 Zego 形成互拆。
      if (_customCapture && !_inlineCapture) {
        for (final int ms in <int>[600, 1500, 3000]) {
          Future<void>.delayed(Duration(milliseconds: ms), () {
            if (!_publishing || _userId.isEmpty || !_customCapture) return;
            RbVoice.instance.reassertSession();
          });
        }
      }
      debugPrint('[Zego] 开始推流 $streamId');
      await _reapplyVoice();

      // v19 自检：同一通电话里做 A/B 对照。
      // 0~N 秒：完全不启本机引擎（纯 Zego 链路）；N 秒后：启引擎 + 切自定义采集。
      // 如果 B 的「右侧声浪」在前一段非零、后一段掉回 0，就等于在真机上证明了
      // 「本机 AVAudioEngine 一跑，Zego 就收不到对方」这条相关性。
      if (deferVoice) {
        voiceFallbackReason = '自检包：前 $voiceDeferSeconds 秒原声，之后自动切变声';
        RbVoice.instance.logf(
            '自检：前 $voiceDeferSeconds 秒走原声（本机引擎不启），到点再切变声链路');
        Future<void>.delayed(Duration(seconds: voiceDeferSeconds), () async {
          if (!_publishing) return;
          diagStage = '变声(引擎开)';
          RbVoice.instance.logf('自检：$voiceDeferSeconds 秒到，启引擎并切自定义采集');
          await _startNativeCapture();
          RbVoice.instance.logf(
              '自检：切换完成 自定义采集=$_customCapture 引擎率=$_nativeSampleRate '
              '回退原因=${voiceFallbackReason ?? '无'}');
        });
      }

      // 接听侧自检：拉流是靠 onRoomStreamUpdate 回调触发的，一旦这个回调没来
      // （时序/重入问题），B 就会一句都听不到 A，而界面上完全看不出异常。
      for (final int ms in <int>[2000, 6000]) {
        Future<void>.delayed(Duration(milliseconds: ms), () {
          RbVoice.instance.logf(
              'Zego 拉流快照(+${ms}ms) 已拉=[${_playingStreams.join(',')}] 推流=$_publishing');
          RbVoice.instance.logSession('拉流快照+${ms}ms');
        });
      }
      // 兜底：3 秒还没拉到任何流，就按固定对端 id 主动拉一次
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (!_publishing || _playingStreams.isNotEmpty) return;
        final String peer = _userId == 'A_User' ? 'B_User' : 'A_User';
        final String peerStream = '${Globals.zegoRoomId}_$peer';
        RbVoice.instance.logf('Zego 兜底：3秒没拉到任何流，主动拉 $peerStream');
        _play(peerStream);
      });
    } catch (e) {
      _publishing = false;
      RbVoice.instance.logf('Zego: 推流失败 $e');
      debugPrint('[Zego] 推流失败: $e');
    }
  }

  Future<void> stopPublish() async {
    if (!_publishing) return;
    _publishing = false;
    // 复位电平监测的"静音计时"，否则上一通的静音会带到下一通，
    // 新通话一开始就误报「对方流持续静音 23s」。
    _silentSince = 0;
    _lastSilentWarn = 0;
    _lastLevelLog = 0;
    _lastCapLog = 0;
    // v32：挂断后必须关掉声浪监测。真机日志里 09:47:52 已 NoPublish，
    // 声浪回调还每 2 秒往 voice.log 写一条「上行声浪 0.0」，一直写到 10:02，
    // 10 分钟纯垃圾日志把 627KB 的现场证据淹掉，排查时全是噪声。
    try {
      await ZegoExpressEngine.instance.stopSoundLevelMonitor();
    } catch (_) {}
    diagStage = '空闲';
    try {
      await _stopNativeCapture();
      await ZegoExpressEngine.instance.stopPublishingStream();
      // v40：每一通结束都把免提复位到听筒，免得下一通无声外放
      Globals.speakerOn = false;
      try {
        await ZegoExpressEngine.instance.setAudioRouteToSpeaker(false);
      } catch (_) {}
      try {
        await RbVoice.instance.setSpeaker(false);
      } catch (_) {}
      debugPrint('[Zego] 停止推流 $_streamId');
    } catch (e) {
      debugPrint('[Zego] 停止推流失败: $e');
    }
  }

  /// 选择变声预设（None = 原声）。未推流时先记住，接听推流后自动补上。
  Future<void> applyVoicePreset(ZegoVoiceChangerPreset preset) async {
    _voicePreset = preset;
    _voicePitch = null;
    if (!_publishing) return;
    try {
      // 预设和音调参数互斥，切回预设前先把音调清零，避免上一次的 pitch 盖掉预设
      await ZegoExpressEngine.instance
          .setVoiceChangerParam(ZegoVoiceChangerParam(0.0));
      await ZegoExpressEngine.instance.setVoiceChangerPreset(preset);
      debugPrint('[Zego] 变声预设 -> ${preset.name}');
    } catch (e) {
      debugPrint('[Zego] 变声预设设置失败: $e');
    }
  }

  /// 用音调参数变声，pitch 取值 -12.0 ~ 12.0，0 为原声。
  Future<void> applyVoicePitch(double pitch) async {
    final double p = pitch.clamp(-12.0, 12.0).toDouble();
    _voicePitch = p;
    _voicePreset = null;
    if (!_publishing) return;
    try {
      await ZegoExpressEngine.instance
          .setVoiceChangerPreset(ZegoVoiceChangerPreset.None);
      await ZegoExpressEngine.instance
          .setVoiceChangerParam(ZegoVoiceChangerParam(p));
      debugPrint('[Zego] 变声音调 -> $p');
    } catch (e) {
      debugPrint('[Zego] 变声音调设置失败: $e');
    }
  }

  /// 推流成功后补设一次变声，避免采集启动把之前设置的变声冲掉
  Future<void> _reapplyVoice() async {
    // 自定义采集链路里的变声由原生 RbVoice（WSOLA/RVC）负责，
    // Zego 自带的变声器不能再叠一遍，否则音调会被抬两次
    if (_customCapture) return;
    try {
      if (_voicePreset != null) {
        await ZegoExpressEngine.instance.setVoiceChangerPreset(_voicePreset!);
        debugPrint('[Zego] 补设变声预设 ${_voicePreset!.name}');
      } else if (_voicePitch != null) {
        await ZegoExpressEngine.instance
            .setVoiceChangerPreset(ZegoVoiceChangerPreset.None);
        await ZegoExpressEngine.instance
            .setVoiceChangerParam(ZegoVoiceChangerParam(_voicePitch!));
        debugPrint('[Zego] 补设变声音调 $_voicePitch');
      }
    } catch (e) {
      debugPrint('[Zego] 补设变声失败: $e');
    }
  }

  // ==================== 2.0 原生变声（自定义采集 + WSOLA） ====================

  /// 起原生采集并把处理后的 PCM 喂回 Zego
  Future<void> _startNativeCapture() async {
    voiceFallbackReason = null;
    // 端侧变声（RVC / LLVC 都跑在 ONNX Runtime 上）只在 iOS 18 及以上启用。
    // 低版本真机证据：iPhone 7 / iOS 12.5.7 一进变形就闪退（日志停在「开始装载
    // LLVC 音色」，进程随即重启）。这类机器本来也不需要变声，直接走 Zego 自带
    // 麦克风这条最朴素的路，少一层自己的采集引擎就少一处炸点。
    bool osSupportsVoice = false;
    try {
      osSupportsVoice = await RbVoice.instance.rvcAvailable();
    } catch (_) {}
    if (!osSupportsVoice) {
      // 低版本（iOS 12 / iPhone 7）彻底不走我们自己的采集引擎了。三条真机证据：
      //  1) 引擎是全双工（采集 + 耳返输出共用一套 IO），占住输出通道后 Zego 的
      //     远端播放出不来，右侧声浪恒 0.0 —— 这就是"B 端一直没声音"；
      //  2) iOS 12 输入节点一次给 4800 帧，踩爆 WSOLA 的内部缓冲（SIGSEGV 闪退）；
      //  3) 抢会话时 AVFAudio 抛 _engine->IsRunning()，进程 SIGABRT（v16 现场）。
      // 这台机器本来就不需要变声，交回 Zego 自带麦克风 + Zego 自己的会话管理最稳。
      voiceFallbackReason = '本机系统不支持端侧变声（需要 iOS 18），这一通是原声';
      diagStage = '原声(引擎关)';
      RbVoice.instance.logf('低版本：本机不启采集引擎，直接走 Zego 自带麦克风');
      _customCapture = false;
      try {
        await ZegoExpressEngine.instance
            .setAudioSource(ZegoAudioSourceType.Microphone);
        await ZegoExpressEngine.instance.enableAudioCaptureDevice(true);
        await ZegoExpressEngine.instance.muteMicrophone(false);
        RbVoice.instance.logf('低版本：已切到 Zego 自带麦克风（采集源 Microphone）');
      } catch (e) {
        debugPrint('[RbVoice] 切回 Zego 自带麦克风失败: $e');
      }
      // A 端锁定的需求是「一律原声」。Zego 自带的变声器是单例状态，
      // 只要历史上有过一次 setVoiceChangerPresetParam，_reapplyVoice 就会在
      // 每通电话把它重新叠到上行人声上 —— A 端就会莫名其妙被抬了音调。
      // 走这条分支时（A 端 / 本机采集没起来）显式关干净。
      _voicePreset = null;
      _voicePitch = null;
      try {
        await ZegoExpressEngine.instance
            .setVoiceChangerPreset(ZegoVoiceChangerPreset.None);
        await ZegoExpressEngine.instance
            .setVoiceChangerParam(ZegoVoiceChangerParam(0.0));
        RbVoice.instance.logf('已关闭 Zego 内置变声（本机走原声链路）');
      } catch (e) {
        debugPrint('[Zego] 关闭内置变声失败: $e');
      }
      return;
    }
    // 兜底：LLVC 能实时用；RVC 只有在装了 T=32 小块（<id>_gen_T32.onnx，
    // 0.32s 一块）时才允许进实时通话。没有快块的旧 RVC（2.32 秒一块）或者
    // 压根没选，仍然强制收敛到 LLVC 默认音色，绝不把 2.3 秒延迟的引擎放进
    // 一通实时电话里。v35：v34 以前这里一刀切把 01–20 全挡掉，T32 模型推上去
    // 也永远不会被用到。
    if (!Globals.isLlvc(Globals.voiceModel) && !Globals.hasFastRvc(Globals.voiceModel)) {
      final String forced = Globals.llvcVoiceModels.first[0];
      RbVoice.instance.logf(
          '音色「${Globals.voiceModel.isEmpty ? "未选" : Globals.voiceModel}」不适合实时通话，本通改用 $forced');
      await Globals.saveVoiceModel(forced);
    } else if (!Globals.isLlvc(Globals.voiceModel)) {
      RbVoice.instance.logf('实时音色：${Globals.voiceModel}（T=32 小块，RVC 40k）');
    }
    try {
      RbVoice.instance.onPcm = _onNativePcm;
      // v20：先把采集源钉回系统麦克风，再让变声挂到 Zego 的采集回调上。
      // 上一通如果停在 Custom，这里不钉回来就没人往 SDK 送 PCM，等于哑掉。
      await ZegoExpressEngine.instance
          .setAudioSource(ZegoAudioSourceType.Microphone);
      await ZegoExpressEngine.instance.enableAudioCaptureDevice(true);
      await ZegoExpressEngine.instance.muteMicrophone(false);
      RbVoice.instance.logf('inline：采集源=Microphone（Zego 自己采，变声在 SDK 回调里做）');
      // 顺序很关键：先让模型/链路就绪，再接 SDK 的采集回调。
      // v32：inline 模式下音高一律传 0。LLVC 是端到端模型，音高参数根本不起作用，
      // 但真机日志里它一直是预设算出来的 9.9 半音（"prewarm 音调=9.9 半音"），
      // 一旦 LLVC 没装载成功、链路回落到 WSOLA 兜底，就会在原本的音高上再叠
      // +9.9 半音 —— 变成又尖又怪的卡通音，比原声还难听。兜底就该是干净的直通。
      _nativeSampleRate = await RbVoice.instance.enable(
        pitch: 0.0,
        voice: osSupportsVoice ? Globals.voiceModel : '',
        inline: true,
      );
      // 增益覆盖：上一通调过就续上，否则用模型自带默认
      if (Globals.llvcGain > 0.1) {
        await RbVoice.instance.setGain(Globals.llvcGain);
      }
      RbVoice.instance.logf(
          'LLVC 增益=${Globals.llvcGain > 0.1 ? Globals.llvcGain.toStringAsFixed(2) : "模型默认"}');
      // 耳返状态跟着全局开关走：上一通开着的，这一通接着开
      await RbVoice.instance.setSidetone(
          on: Globals.sidetoneEnabled, volume: Globals.sidetoneVolume);
      if (_nativeSampleRate <= 0) {
        // 自己的采集没起来，回退 Zego 自带麦克风，至少能通话
        _customCapture = false;
        voiceFallbackReason = '变声引擎没启动（采集采样率为 0），这一通是原声';
        debugPrint('[RbVoice] 采集没起来，回退 Zego 自带麦克风');
        RbVoice.instance.logf('采集没起来，回退 Zego 自带麦克风');
        // 原生采集没起来，先停掉残留引擎，避免和 Zego 自带麦抢音频会话
        await RbVoice.instance.stop();
        await ZegoExpressEngine.instance.enableAudioCaptureDevice(true);
        await ZegoExpressEngine.instance.muteMicrophone(false);
        return;
      }
      // v20：不再切自定义采集源。变声已经挂在 Zego 自己的采集回调上，
      // 采集源保持 Microphone —— 整机只有 Zego 一套音频 IO，
      // 远端播放不会再被我们自己的引擎拆掉（v16/v19 的哑都是这么来的）。
      _inlineCapture = true;
      _customCapture = true;
      diagStage = '变声(Zego采集回调)';
      RbVoice.instance.logf(
          'Zego 采集源保持 Microphone（inline：改的是 SDK 采集回调里的 PCM）');
      debugPrint('[RbVoice] 采集启动 rate=$_nativeSampleRate voice=${Globals.voiceModel} inline=true');
    } catch (e) {
      _customCapture = false;
      voiceFallbackReason = '变声引擎启动异常（$e），这一通是原声';
      debugPrint('[RbVoice] 采集启动失败: $e');
      RbVoice.instance.logf('采集启动失败: $e，回退原声');
      try {
        await RbVoice.instance.stop();
        await ZegoExpressEngine.instance.enableAudioCaptureDevice(true);
        await ZegoExpressEngine.instance.muteMicrophone(false);
      } catch (_) {}
    }
  }

  /// 通话中切换音色（iOS 16+ 才可能生效，iOS 12 上直接返回 false）
  Future<bool> setVoiceModel(String id) async {
    await Globals.saveVoiceModel(id);
    voiceFallbackReason = null;
    if (!_customCapture) return false;
    try {
      return await RbVoice.instance.setVoice(id);
    } catch (e) {
      debugPrint('[RbVoice] 切换音色失败: $e');
      return false;
    }
  }

  Future<void> _stopNativeCapture() async {
    // 这里原来有 if (!_customCapture) return。问题在于"启用过程中途失败"的情形：
    // 原生侧可能已经 _running=YES 并挂上了采集回调，而 Dart 侧 _customCapture
    // 已经被置 false —— 于是收尾不会调原生 stop，引擎带着上一通的 _zRing/_zCount
    // 活到下一通。startInlineEngine 开头 `if (_running && _inline) return YES`
    // 会直接复用这份脏状态，新一通开头就可能放上一通的残留音频。
    // 原生 stop 本身是幂等的，无条件调用最稳。
    _customCapture = false;
    final bool inline = _inlineCapture;
    _inlineCapture = false;
    try {
      await RbVoice.instance.stop();
      if (!inline) {
        await ZegoExpressEngine.instance
            .setAudioSource(ZegoAudioSourceType.Microphone);
      }
    } catch (e) {
      debugPrint('[RbVoice] 采集关闭失败: $e');
    }
  }

  /// v40：免提开关。Zego 的 setAudioRouteToSpeaker 和原生 AVAudioSession
  /// PortOverride 一起设：Zego 负责外放/听筒与自身音频设备同步，原生负责
  /// 压过插件自己会话里的 override=None（否则只调 Zego 在本 App 里不生效）。
  Future<void> setSpeaker(bool on) async {
    Globals.speakerOn = on;
    try {
      await ZegoExpressEngine.instance.setAudioRouteToSpeaker(on);
    } catch (e) {
      debugPrint('[Zego] setAudioRouteToSpeaker 失败: $e');
    }
    bool ok = false;
    try {
      ok = await RbVoice.instance.setSpeaker(on);
    } catch (e) {
      debugPrint('[RbVoice] setSpeaker 失败: $e');
    }
    String route = '';
    try {
      final Map<String, dynamic> info = await RbVoice.instance.audioInfo();
      route = (info['route'] ?? '').toString();
    } catch (_) {}
    final String msg =
        '免提 ${on ? "开" : "关"} 原生=${ok ? "ok" : "failed"} 路由=$route';
    RbVoice.instance.logf(msg);
    debugPrint('[Audio] $msg');
  }

  /// 开/关耳返：B 端一边听对方，一边听自己变声后的效果
  Future<void> setSidetone(bool on, {double? volume}) async {
    Globals.sidetoneEnabled = on;
    if (volume != null) Globals.sidetoneVolume = volume;
    await RbVoice.instance
        .setSidetone(on: on, volume: Globals.sidetoneVolume);
  }

  /// 实时改 LLVC 输出增益（0.1~4.0）。0 表示交回模型默认值。
  /// 24k 默认 1.10、16k 默认 1.30，都是按闸门实测的等响度值。
  Future<void> setNativeVoiceGain(double gain) async {
    final double g = gain <= 0.1 ? 0.0 : gain.clamp(0.1, 4.0).toDouble();
    Globals.llvcGain = g;
    if (g <= 0.1) return;
    try {
      await RbVoice.instance.setGain(g);
      RbVoice.instance.logf('增益改为 ${g.toStringAsFixed(2)}');
    } catch (e) {
      debugPrint('[RbVoice] 改增益失败: $e');
    }
  }

  /// 实时改音调：正值升调（偏女），负值降调（偏男），0 为原声
  Future<void> setNativeVoicePitch(double semitones) async {
    Globals.nativeVoicePitch = semitones.clamp(-12.0, 12.0).toDouble();
    if (!_customCapture) return;
    try {
      await RbVoice.instance.setPitch(Globals.nativeVoicePitch);
    } catch (e) {
      debugPrint('[RbVoice] 改音调失败: $e');
    }
  }

  ZegoAudioSampleRate _rateEnum(int sr) {
    switch (sr) {
      case 16000:
        return ZegoAudioSampleRate.SampleRate16K;
      case 22050:
        return ZegoAudioSampleRate.SampleRate22K;
      case 24000:
        return ZegoAudioSampleRate.SampleRate24K;
      case 32000:
        return ZegoAudioSampleRate.SampleRate32K;
      case 44100:
        return ZegoAudioSampleRate.SampleRate44K;
      default:
        return ZegoAudioSampleRate.SampleRate48K;
    }
  }

  /// 16bit 单声道 PCM → Zego 自定义采集通道
  void _onNativePcm(Uint8List data) {
    if (!_publishing || data.isEmpty) return;
    // inline 模式下原生不再回吐 PCM（数据直接在 Zego 采集回调里换掉了），
    // 这里只做兜底，防止误把采集源又顶成自定义。
    if (_inlineCapture) return;
    _pcmCount++;
    if (_pcmCount == 1 || _pcmCount % 500 == 0) {
      RbVoice.instance.logf('Zego: 第 $_pcmCount 帧 PCM 长度=${data.length} rate=$_nativeSampleRate');
      RbVoice.instance.logFootprint('PCM');
    }
    try {
      ZegoExpressEngine.instance.sendCustomAudioCapturePCMData(
        data,
        data.length,
        ZegoAudioFrameParam(
          _rateEnum(_nativeSampleRate),
          ZegoAudioChannel.Mono,
        ),
        channel: ZegoPublishChannel.Main,
      );
    } catch (e) {
      debugPrint('[RbVoice] 送帧失败: $e');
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
    _roomJoined = false;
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
