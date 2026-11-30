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

  /// 开启变声（同时开始采集）。pitch 单位是半音：+8 ≈ 男声变女声。
  /// 返回设备实际采集采样率（0 = 启动失败），Dart 侧据此选 Zego 帧参数。
  Future<int> enable({double pitch = 8.0}) async {
    await _hook();
    final dynamic rate = await _channel.invokeMethod<dynamic>(
      'enable',
      <String, dynamic>{'pitch': pitch},
    );
    if (rate is int) return rate;
    if (rate is num) return rate.toInt();
    return 0;
  }

  /// 实时改音调，范围 -12 ~ 12，0 为原声。
  Future<void> setPitch(double semitones) async {
    await _hook();
    await _channel.invokeMethod<void>(
      'setPitch',
      <String, dynamic>{'pitch': semitones},
    );
  }

  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
    onPcm = null;
  }
}
