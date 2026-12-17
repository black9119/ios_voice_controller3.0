import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';

/// 原生变声桥接。
///
/// 三个方法：
///   - [enable]   开麦 + 起 WSOLA 变声（pitch 为半音，>0 抬高变女声）
///   - [setPitch] 通话中实时改音调
///   - [stop]     关麦、释放引擎、销毁 DSP 上下文
///
/// 处理完的 PCM 通过 [onPcm] 回调吐出（16bit 小端、单声道、48kHz，
/// 与 Zego `sendCustomAudioCapturePCMData` 要求的格式一致）。
class RbVoice {
  RbVoice._();
  static final RbVoice instance = RbVoice._();

  static const MethodChannel _channel = MethodChannel('rb_voice');

  void Function(Uint8List data)? onPcm;

  bool _hooked = false;
  Future<bool>? _warming;

  /// 打一行日志到原生侧，同时落盘到沙盒 Documents/rvc/voice.log。
  /// 闪退后可事后拉文件查证，不依赖实时 syslog。
  void logf(String msg) {
    _channel.invokeMethod<void>('log', msg).catchError((Object _) => null);
  }

  /// 打内存占用（判断是否被系统 jetsam 杀掉）
  /// 打一份音频会话现场：category/mode/采样率/输出音量/当前路由。
  /// 「对方没声音」到底是没拉到流还是播放被掐，这条一出来就能定性。
  void logSession(String tag) {
    _channel.invokeMethod<void>('logSession', tag).catchError((Object _) => null);
  }

  void logFootprint(String tag) {
    _channel.invokeMethod<void>('logFootprint', tag).catchError((Object _) => null);
  }

  /// 预热：提前把音色模型编译+装载好。选音色时或进通话页时调用一次，
  /// 这样接听那一刻直接开采集出声，不需要现场编译 230MB 的模型。
  Future<bool> preload(String voice) {
    if (voice.isEmpty) return Future<bool>.value(false);
    final Future<bool> f = _channel
        .invokeMethod<int>('preload', <String, dynamic>{'voice': voice})
        .then<bool>((int? v) => v == 1, onError: (Object _) => false);
    _warming = f;
    return f;
  }

  Future<void> _hook() async {
    if (_hooked) return;
    _hooked = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      if (call.method == 'pcm') {
        final Uint8List? data = _asBytes(call.arguments);
        if (data != null) onPcm?.call(data);
      }
      return null;
    });
  }

  Uint8List? _asBytes(dynamic arg) {
    if (arg is Uint8List) return arg;
    if (arg is List) return Uint8List.fromList(arg.cast<int>());
    return null;
  }

  /// 预热麦克风引擎（含系统 VPIO）。
  ///
  /// VPIO 初始化会走 AVFCapture 的全局设备锁，如果和 Zego 首次枚举设备同时发生
  /// 就会死锁（接听瞬间闪退）。所以进通话页、选音色时先起好，接听只做轻量校正。
  /// 返回采集采样率，0 表示没起来。
  ///
  /// [pitch] 预热时就把当前预设的半音带上：shifter 是按这个值创建并做变调的，
  /// 预热不传就会用插件默认的 8.0，之后 enable 传别的值也改不动已经在跑的那个。
  Future<int> prewarm({double pitch = 8.0, bool vpio = true, bool inline = false}) async {
    await _hook();
    try {
      final dynamic rate = await _channel
          .invokeMethod<dynamic>('prewarm',
              <String, dynamic>{'pitch': pitch, 'vpio': vpio, 'inline': inline})
          .timeout(const Duration(seconds: 6));
      if (rate is int) return rate;
      if (rate is num) return rate.toInt();
    } catch (_) {}
    return 0;
  }

  /// 开启变声（同时开始采集）。pitch 单位是半音：+8 ≈ 男声变女声。
  /// [voice] 为空走 WSOLA 变调（2.0 原逻辑）；传音色 id 则走端侧 RVC，
  /// 但只有 iOS 16+ 且该音色模型已放入 App 沙盒 rvc 目录时才生效。
  /// [inline] 为 true 时不自建 AVAudioEngine，改成挂在 Zego 自己的采集回调上处理，
  /// 整机只保留 Zego 一套音频 IO（这是"本机一起引擎就听不到对方"的正解）。
  /// 返回设备实际采集采样率（0 = 启动失败），Dart 侧据此选 Zego 帧参数。
  Future<int> enable({double pitch = 8.0, String voice = '', bool inline = false}) async {
    await _hook();
    // 有预热任务就先等它完成，保证接听后第一帧就是变声后的声音
    final Future<bool>? warming = _warming;
    if (warming != null) {
      await warming.timeout(const Duration(seconds: 8), onTimeout: () => false);
      _warming = null;
    }
    dynamic rate;
    try {
      // 原生侧万一卡在设备锁上，3 秒就放弃，别把整条接听流程拖死
      rate = await _channel.invokeMethod<dynamic>(
        'enable',
        <String, dynamic>{'pitch': pitch, 'voice': voice, 'inline': inline},
      ).timeout(const Duration(seconds: 3));
    } catch (_) {
      return 0;
    }
    if (rate is int) return rate;
    if (rate is num) return rate.toInt();
    return 0;
  }

  /// 通话中切换音色。返回 true 表示端侧模型装载成功（此时才真正 RVC 变声）。
  Future<bool> setVoice(String voice) async {
    await _hook();
    try {
      final int? ok = await _channel.invokeMethod<int>(
        'setVoice',
        <String, dynamic>{'voice': voice},
      );
      return ok == 1;
    } catch (_) {
      return false;
    }
  }

  /// 当前设备是否支持端侧 RVC（iOS 16+）。iOS 12 返回 false。
  /// 音频链路一次性快照（权限/会话/路由/引擎采样率），排查用
  Future<Map<String, dynamic>> audioInfo() async {
    try {
      final Map<String, dynamic>? m =
          await _channel.invokeMapMethod<String, dynamic>('audioInfo');
      return m ?? <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  Future<bool> rvcAvailable() async {
    try {
      final int? ok = await _channel.invokeMethod<int>('rvcAvailable');
      return ok == 1;
    } catch (_) {
      return false;
    }
  }

  /// 当前音色的端侧模型是否已装载成功。true 才说明真的在跑 RVC。
  Future<bool> voiceReady() async {
    try {
      final int? ok = await _channel.invokeMethod<int>('voiceReady');
      return ok == 1;
    } catch (_) {
      return false;
    }
  }

  /// 实时改音调，范围 -12 ~ 12，0 为原声。
  Future<void> setPitch(double semitones) async {
    await _hook();
    await _channel.invokeMethod<void>(
      'setPitch',
      <String, dynamic>{'pitch': semitones},
    );
  }

  /// 降噪开关 / 等级（level 0 轻、1 标准、2 强）。通话中也能改。
  Future<void> setDenoise({bool on = true, int level = 1}) async {
    await _hook();
    try {
      await _channel.invokeMethod<void>('setDenoise', <String, dynamic>{
        'on': on ? 1 : 0,
        'level': level,
      });
    } catch (_) {}
  }

  /// 放一声 880Hz 自检音，验证本机输出链路（会话/路由/引擎）是否活着。
  Future<void> playProbe() async {
    try {
      await _channel.invokeMethod<void>('playProbe');
    } catch (_) {}
  }

  /// 立刻把音频会话抢回 PlayAndRecord/VoiceChat。
  ///
  /// 铃声走的是 audioplayers，它 stop 的时候会把自己那套会话关掉，
  /// 整个 App 会掉回 SoloAmbient，Zego 的播放和耳返同时哑掉。
  /// 接听流程里停完铃声马上调一次，剩下交给原生看门狗兜。
  Future<void> reassertSession() async {
    try {
      await _channel.invokeMethod<void>('reassertSession');
    } catch (_) {}
  }

  /// 开/关耳返：把自己的变声结果在本机放出来听。
  ///
  /// 走的是采集引擎自己的播放节点，和 Zego 的远端播放是两条独立通路，
  /// 所以能同时听到对方的声音和自己的变声效果。
  /// 外放时容易形成"麦克风收回音箱"的回授啸叫，测试建议戴耳机。
  Future<void> setSidetone({bool on = false, double volume = 0.6}) async {
    await _hook();
    try {
      await _channel.invokeMethod<void>('setSidetone', <String, dynamic>{
        'on': on,
        'volume': volume,
      });
    } catch (_) {}
  }

  /// 实时改 LLVC 输出增益（0.1~4.0，越界忽略）。
  ///
  /// 真机上调音量用，改完立刻生效，不用重编：
  ///   24k 模型默认 1.10，16k 模型默认 1.30，都是按闸门实测的电平等响度值。
  /// 如果你觉得比原声小，往上加 0.2~0.4 试；觉得发炸往下减。
  Future<void> setGain(double gain) async {
    await _hook();
    try {
      await _channel.invokeMethod<void>('setGain', <String, dynamic>{
        'gain': gain,
      });
    } catch (_) {}
  }

  /// v40：免提开关。直接改共享 AVAudioSession 的输出端口覆盖：
  /// true = 扬声器外放，false = 回到听筒。返回原生是否设置成功。
  Future<bool> setSpeaker(bool on) async {
    await _hook();
    try {
      final bool? ok = await _channel.invokeMethod<bool>(
        'setSpeaker',
        <String, dynamic>{'on': on},
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
    onPcm = null;
  }
}
