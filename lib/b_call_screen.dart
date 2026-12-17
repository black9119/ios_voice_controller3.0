import 'dart:async';
import 'dart:ui' show FontFeature;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:rb_voice/rb_voice.dart';
import 'package:zego_express_engine/zego_express_engine.dart';

import 'app_fonts.dart';
import 'audio_manager.dart';
import 'dialer_screen.dart';
import 'glass.dart';
import 'globals.dart';
import 'pressable.dart';
import 'zego_service.dart';

/// B 端：图11 接听页（常驻等待来电）
class BCallScreen extends StatefulWidget {
  const BCallScreen({super.key});

  @override
  State<BCallScreen> createState() => _BCallScreenState();
}

class _BCallScreenState extends State<BCallScreen> {
  static const Color _panel = Color(0xFF2C2C2E);
  static const Color _chip = Color(0xFF3A3A3C);
  static const Color _chipActive = Color(0xFF46415C);
  static const Color _grey = Color(0xFF8E8E93);
  static const Color _green = Color(0xFF34C759);
  static const Color _red = Color(0xFFFF3B30);

  final ZegoService _zego = ZegoService();

  // idle 等待来电 / ringing 来电中 / in_call 通话中
  String _status = 'idle';
  String _number = '';
  String _recordId = '';
  int _seconds = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    Globals.speakerOn = false; // v40：每次进来默认听筒
    _zego.onSignalReceived = _onSignal;
    await _zego.loginRoom('B_User');
    // 上次选过音色进页面就预热，接听那一刻直接是变声后的声音
    if (Globals.voiceModel.isNotEmpty) {
      RbVoice.instance.preload(Globals.voiceModel);
    }
    // 降噪参数下发到原生侧（通话开始时还会再下发一次）
    await RbVoice.instance.setDenoise(
      on: Globals.denoiseOn,
      level: Globals.denoiseLevel,
    );
    if (!mounted) return;
    setState(() {});
  }

  void _onSignal(Map<String, dynamic> data) {
    final String type = (data['type'] ?? '').toString();
    if (type == 'invite') {
      if (_status != 'idle') return; // 通话中不再接新来电
      _number = (data['number'] ?? '').toString();
      _status = 'ringing';
      // 用户可能正停在拨号盘/联系人这些二级页面（B 端首页才是通话页），
      // 来电界面会被盖住，只听到铃声却找不到接听按钮。先把上层路由全部收回。
      if (mounted) {
        final NavigatorState nav = Navigator.of(context);
        if (nav.canPop()) {
          nav.popUntil((Route<dynamic> r) => r.isFirst);
        }
      }
      if (mounted) setState(() {});
      RbVoice.instance.logf('来电 ${_number}');
      // 振铃阶段不再预热麦克风引擎。真机 B 端日志：来电时预热，会话还停在铃声的
      // Playback/44100，引擎就按 44100 建好了；接听时会话切成 48000，引擎被停、
      // 拉起报 -10868，只能重搭——那一下正好把 Zego 的输出单元拆掉，右侧声浪整段 0.0。
      // 现在改成：接听时先停铃声、把会话锁到 48k，再预热（见 _accept）。
      RbVoice.instance.logf('来电：振铃阶段不预热引擎（等接听、会话锁 48k 后再起）');
      _createRecord();
      AudioManager().startRing(); // B 端振铃
    } else if (type == 'hangup' || type == 'reject') {
      if (_status == 'idle') return;
      _finishTalk();
    }
  }

  Future<void> _createRecord() async {
    _recordId = await Globals.addCallRecord(_number, direction: 'in');
  }

  void _startTimer() {
    _timer?.cancel();
    _seconds = 0;
    _timer = Timer.periodic(const Duration(seconds: 1), (Timer t) {
      if (!mounted) return;
      setState(() => _seconds++);
    });
  }

  Future<void> _openDialer() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext c) => const DialerScreen(),
      ),
    );
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _accept() async {
    if (_status == 'in_call') return;
    RbVoice.instance.logf('接听：停铃声');
    await AudioManager().stop(); // 先停铃声，再开麦
    // audioplayers 停铃声会把音频会话一起关掉，App 掉回 SoloAmbient，
    // 对方的声音和耳返就全没了。停完立刻抢回来，稍后再补一次。
    await Future<void>.delayed(const Duration(milliseconds: 120));
    // 只在推流前抢一次会话（此时 Zego 还没开始播远端流，不会和它抢）。
    // 之前 900ms 那次落在通话中，会把 Zego 的输出单元拆掉，远端彻底没声。
    await RbVoice.instance.reassertSession();
    setState(() => _status = 'in_call');
    _startTimer();
    // 仅在启用原生变声时预热引擎；原声模式不起 VPIO，避免与 Zego 抢锁。
    // v20：预热只装模型（inline），绝不建 AVAudioEngine。
    if (Globals.useNativeVoice && ZegoService.voiceDeferSeconds == 0) {
      // 等麦克风引擎先就绪，最多等 1.5 秒；没就绪也继续，
      // 原生侧还有 3 秒兜底，绝不会把接听流程卡死
      final int warm = await RbVoice.instance
          .prewarm(
              pitch: Globals.nativeVoicePitch,
              vpio: Globals.vpioEnabled,
              inline: true)
          .timeout(const Duration(milliseconds: 1500), onTimeout: () => 0);
      RbVoice.instance.logf('接听：预热结果 rate=$warm（inline：只装模型）');
    } else if (Globals.useNativeVoice) {
      RbVoice.instance.logf(
          '接听：自检包，前 ${ZegoService.voiceDeferSeconds} 秒不起引擎，到点再切变声');
    }
    // 放一声 880Hz 自检音：听到=本机输出链路正常，听不到=问题在本机，别再去查对方。
    // v23：开了变声（inline）就不放了 —— 它会从喇叭出来被麦克风收进去，
    // 经过变声变成一声怪叫传给对方，A 那边听到的是"啾"。
    if (!(Globals.useNativeVoice && ZegoService.voiceDeferSeconds == 0)) {
      RbVoice.instance.playProbe();
    }
    RbVoice.instance.logFootprint('接听前');
    await _zego.send(<String, dynamic>{'type': 'accept'});
    RbVoice.instance.logf('接听：已发出 accept，开始推流');
    await _zego.startPublish(); // 推自己的麦克风流
    RbVoice.instance.logf('接听：推流流程结束');
    // 变声链路没起来时明确提示，避免「对象说完全没变声」而这边毫不知情
    final String? fallback = _zego.voiceFallbackReason;
    if (fallback != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(fallback),
          duration: const Duration(seconds: 5),
          backgroundColor: const Color(0xFFB3261E),
        ),
      );
    }
    if (_recordId.isNotEmpty) {
      await Globals.updateCallRecord(_recordId, answered: true);
    }
  }

  Future<void> _hangUp() async {
    if (_status == 'idle') return;
    await _zego.send(<String, dynamic>{'type': 'hangup'});
    await _finishTalk();
  }

  Future<void> _finishTalk() async {
    _timer?.cancel();
    await AudioManager().stop();
    await _zego.stopPublish();
    final int duration = _seconds;
    final bool answered = _status == 'in_call';
    _status = 'idle';
    if (mounted) setState(() {});
    if (_recordId.isNotEmpty) {
      await Globals.updateCallRecord(
        _recordId,
        duration: duration,
        answered: answered,
      );
    }
    _recordId = '';
    _number = '';
    _seconds = 0;
  }

  Future<void> _sendCommand(String action) async {
    await _zego.send(<String, dynamic>{'type': 'command', 'action': action});
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(action == 'busy' ? '已发送：播放忙音' : '已发送：播放空号'),
        duration: const Duration(milliseconds: 800),
      ),
    );
  }

  // ---------------- 变声预设（下拉选择） ----------------

  String get _denoiseText {
    if (!Globals.denoiseOn) return '关';
    if (Globals.denoiseLevel <= 0) return '轻';
    if (Globals.denoiseLevel >= 2) return '强';
    return '标准';
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _applyVoiceModel(String id) async {
    setState(() {
      Globals.voiceModel = id;
    });
    await Globals.saveVoiceModel(id);
    // 选好就预编译模型，接听那一刻直接开采集出声，不再现编译
    if (id.isNotEmpty) {
      RbVoice.instance.preload(id);
    }
    if (!mounted) return;
    setState(() {});
    // 通话中才需要考虑“这通能不能当场生效”：如果这通是从「原声」接的，
    // 原生采集压根没起，再改音色也只能等下一通。
    // 这里必须真的下发一次：原生的 switchVoice 在 inline 运行中是直接拒绝的
    // （装载持锁 0.3s 会卡死音频线程），以前界面不调用、却照样显示"已生效"，
    // 用户会以为切成功了而实际没变。
    String timing;
    if (!_zego.isPublishing) {
      timing = '（接听后生效）';
    } else if (!_zego.isNativeCaptureOn) {
      timing = '（本通从原声开始，下一通生效）';
    } else {
      final bool ok = await _zego.setVoiceModel(id);
      timing = ok ? '' : '（通话中不切引擎，下一通生效）';
    }
    // v35：只有没装 T32 小块的旧 RVC 才会在接听那一刻被换成 LLVC 默认音色。
    final String note =
        (id.isNotEmpty && !Globals.isLlvc(id) && !Globals.hasFastRvc(id))
            ? '  · 缺 T32 小块，接听时会自动换成 ${Globals.voiceLabel(Globals.llvcVoiceModels.first[0])}'
            : '';
    _snack(id.isEmpty ? '已切回原声$timing' : '${Globals.voiceLabel(id)}$timing$note');
  }

  Future<void> _openPresetPicker() async {
    final String? picked = await showCupertinoModalPopup<String>(
      context: context,
      builder: (BuildContext c) => _sheet(
        title: '端侧音色',
        child: ListView(
          padding: EdgeInsets.zero,
          children: <Widget>[
            _sheetHeader('原声'),
            _modelTile(const <String>['', '原声（关闭变声）']),
            _sheetHeader('真实感音色 LLVC · 约 35ms 延迟'),
            ...Globals.llvcVoiceModels.map(_modelTile),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    if (picked == null) return;
    await _applyVoiceModel(picked);
  }

  Widget _sheet({required String title, required Widget child}) {
    return Container(
      height: 560,
      decoration: const BoxDecoration(
        color: Color(0xF21C1C1E),
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 10),
              child: Row(
                children: <Widget>[
                  Text(
                    title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
                  Pressable(
                    onTap: () => Navigator.of(context).pop(),
                    child: const Text(
                      '完成',
                      style: TextStyle(color: Color(0xFF0A84FF), fontSize: 15),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(color: Color(0x33FFFFFF), height: 1),
            Expanded(child: child),
          ],
        ),
      ),
    );
  }

  Widget _sheetHeader(String text) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 6),
      child: Text(
        text,
        style: const TextStyle(color: Color(0x8AFFFFFF), fontSize: 12),
      ),
    );
  }

  Widget _modelTile(List<String> m) {
    final String id = m[0];
    final String name = m[1];
    final bool sel = Globals.voiceModel == id;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => Navigator.of(context).pop(id),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
        color: sel ? const Color(0x1F0A84FF) : Colors.transparent,
        child: Row(
          children: <Widget>[
            Text(
              name,
              style: const TextStyle(color: Colors.white, fontSize: 15),
            ),
            const Spacer(),
            if (sel)
              const Padding(
                padding: EdgeInsets.only(left: 8),
                child: Icon(CupertinoIcons.checkmark,
                    color: Color(0xFF0A84FF), size: 16),
              ),
          ],
        ),
      ),
    );
  }

  /// v40：免提（扬声器外放）。和 A 端走同一套 Zego + 原生 AVAudioSession 路由。
  Future<void> _toggleSpeaker() async {
    final bool next = !Globals.speakerOn;
    setState(() {});
    await _zego.setSpeaker(next);
    if (!mounted) return;
    setState(() {});
    _snack(next ? '免提已开（扬声器外放）' : '免提已关（听筒）');
  }

  /// 耳返：把自己的变声结果放出来听。开着外放会啸叫，提示戴耳机。
  Future<void> _toggleSidetone() async {
    final bool next = !Globals.sidetoneEnabled;
    await ZegoService().setSidetone(next);
    if (!mounted) return;
    setState(() {});
    _snack(next ? '耳返已开：现在能听到自己的变声（外放易啸叫，建议戴耳机）' : '耳返已关闭');
  }

  Future<void> _toggleDenoise() async {
    bool on;
    int level;
    if (!Globals.denoiseOn) {
      on = true;
      level = 1;
    } else if (Globals.denoiseLevel < 2) {
      on = true;
      level = Globals.denoiseLevel + 1;
    } else {
      on = false;
      level = 2;
    }
    setState(() {
      Globals.denoiseOn = on;
      Globals.denoiseLevel = level;
    });
    await Globals.saveDenoise(on, level);
    await RbVoice.instance.setDenoise(on: on, level: level);
    _snack(on ? '降噪已开（$_denoiseText）' : '降噪已关闭');
  }

  Future<void> _openFineTune() async {
    double value = Globals.presetOffset;
    // 增益：没调过就用模型默认（24k 1.10），调过就用上次的值
    double gain = Globals.llvcGain > 0.1 ? Globals.llvcGain : 0.89;
    final double? result = await showCupertinoModalPopup<double>(
      context: context,
      builder: (BuildContext c) => Container(
        height: 320,
        decoration: const BoxDecoration(
          color: Color(0xF21C1C1E),
          borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
        ),
        child: StatefulBuilder(
          builder: (BuildContext ctx, StateSetter setLocal) {
            return Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 14, 18, 0),
                  child: Row(
                    children: <Widget>[
                      Text(
                        '微调 ${Globals.currentPreset.name}',
                        style: const TextStyle(color: Colors.white, fontSize: 16),
                      ),
                      const Spacer(),
                      Pressable(
                        onTap: () => Navigator.of(ctx).pop(value),
                        child: const Text('完成',
                            style:
                                TextStyle(color: Color(0xFF0A84FF), fontSize: 15)),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${value >= 0 ? '+' : ''}${value.toStringAsFixed(1)} 半音',
                  style: const TextStyle(color: Colors.white, fontSize: 20),
                ),
                Slider(
                  value: value,
                  min: -3.0,
                  max: 3.0,
                  divisions: 12,
                  activeColor: const Color(0xFF0A84FF),
                  onChanged: (double v) => setLocal(() => value = v),
                ),
                const Text(
                  '在当前预设上整体压低沉或抬尖一点，范围 ±3 半音',
                  style: TextStyle(color: _grey, fontSize: 12),
                ),
                const SizedBox(height: 8),
                Text(
                  '输出增益 ${gain.toStringAsFixed(2)}×',
                  style: const TextStyle(color: Colors.white, fontSize: 15),
                ),
                Slider(
                  value: gain,
                  min: 0.6,
                  max: 2.4,
                  divisions: 36,
                  activeColor: const Color(0xFF0A84FF),
                  // 只动 LLVC 的输出电平，立刻生效，不用挂断重连
                  onChanged: (double v) {
                    setLocal(() => gain = v);
                    _zego.setNativeVoiceGain(v);
                  },
                ),
                const Text(
                  '变声输出音量。觉得比原声小就往上推，发炸就往下减',
                  style: TextStyle(color: _grey, fontSize: 12),
                ),
              ],
            );
          },
        ),
      ),
    );
    if (result == null) return;
    await Globals.savePresetOffset(result);
    await _zego.setNativeVoicePitch(Globals.nativeVoicePitch);
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _saveAll() async {
    await Globals.savePreset(Globals.presetId);
    await Globals.savePresetOffset(Globals.presetOffset);
    await Globals.saveDenoise(Globals.denoiseOn, Globals.denoiseLevel);
    _snack('已保存：${Globals.currentPreset.name} · 降噪$_denoiseText');
  }

  @override
  void dispose() {
    _timer?.cancel();
    AudioManager().stop();
    _zego.stopPublish();
    _zego.onSignalReceived = null;
    _zego.logoutRoom();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: CallBackground(
        child: SafeArea(
          child: Column(
            children: <Widget>[
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: <Widget>[
                    Pressable(
                      onTap: _openDialer,
                      pressedScale: 0.92,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: const Color(0xFF3A3A3C),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(CupertinoIcons.chevron_left,
                                color: Color(0xFF0A84FF), size: 16),
                            SizedBox(width: 2),
                            Text(
                              '拨号键盘',
                              style: TextStyle(
                                color: Color(0xFF0A84FF),
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const Spacer(),
                    const Text(
                      'B 端（控制）',
                      style: TextStyle(color: Color(0x8AFFFFFF), fontSize: 14),
                    ),
                    const Spacer(),
                    const SizedBox(width: 82),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    _number.isEmpty ? '等待来电' : _number,
                    maxLines: 1,
                    style: TextStyle(
                      color: _number.isEmpty
                          ? const Color(0xFF6E6E73)
                          : Colors.white,
                      fontFamily: AppFonts.displayFamily,
                      fontSize: 34,
                      fontWeight: FontWeight.w300,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _status == 'ringing'
                    ? '来电中...'
                    : Globals.formatDuration(_seconds),
                style: const TextStyle(
                  color: _grey,
                  fontSize: 20,
                  fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 18),
              Expanded(
                child: SingleChildScrollView(
                  child: _buildPanel(),
                ),
              ),
              _buildCommandRow(),
              const SizedBox(height: 18),
              _buildAnswerRow(),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPanel() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: GlassPanel(
        tint: const Color(0x16FFFFFF),
        blur: 28,
        radius: const BorderRadius.all(Radius.circular(14)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text(
                '变声与指令面板',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white, fontSize: 15),
              ),
              const SizedBox(height: 10),
              _pickerRow(
                  label: '端侧音色',
                  value: Globals.voiceModel.isEmpty
                      ? '原声'
                      : Globals.voiceLabel(Globals.voiceModel),
                  onTap: _openPresetPicker),
              const SizedBox(height: 6),
              Text(
                Globals.voiceModel.isEmpty
                    ? '不变声，系统直采原声'
                    : '已装载端侧音色：${Globals.voiceLabel(Globals.voiceModel)}',
                style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 11),
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  _chipBox('降噪·$_denoiseText', Globals.denoiseOn, _toggleDenoise),
                  const SizedBox(width: 8),
                  _chipBox('免提', Globals.speakerOn, _toggleSpeaker),
                  const SizedBox(width: 8),
                  _chipBox('耳返', Globals.sidetoneEnabled, _toggleSidetone),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: <Widget>[
                  _panelButton('微调', CupertinoIcons.slider_horizontal_3, _openFineTune),
                  _panelButton('保存', CupertinoIcons.arrow_down_to_line, _saveAll),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 胶囊款下拉：整行 999 圆角，右侧 chevron
  Widget _pickerRow({
    required String label,
    required String value,
    required VoidCallback onTap,
  }) {
    return Pressable(
      onTap: onTap,
      pressedScale: 0.97,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        decoration: BoxDecoration(
          color: _chip,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: const Color(0x1FFFFFFF), width: 1),
        ),
        child: Row(
          children: <Widget>[
            Text(
              label,
              style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 13),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                value,
                textAlign: TextAlign.right,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
            ),
            const SizedBox(width: 4),
            const Icon(CupertinoIcons.chevron_down,
                color: Color(0xFF0A84FF), size: 14),
          ],
        ),
      ),
    );
  }

  Widget _chipBox(String label, bool selected, VoidCallback onTap) {
    return Pressable(
      onTap: onTap,
      pressedScale: 0.93,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? _chipActive : _chip,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (selected)
              const Padding(
                padding: EdgeInsets.only(right: 4),
                child: Icon(CupertinoIcons.checkmark, color: Colors.white, size: 12),
              ),
            Text(
              label,
              style: const TextStyle(color: Colors.white, fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }

  Widget _panelButton(String label, IconData icon, VoidCallback onTap) {
    return Pressable(
      onTap: onTap,
      pressedScale: 0.93,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: const Color(0xFF3A3A3C),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, color: const Color(0xFF0A84FF), size: 16),
            const SizedBox(width: 6),
            Text(label,
                style: const TextStyle(color: Colors.white, fontSize: 13)),
          ],
        ),
      ),
    );
  }

  Widget _buildCommandRow() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: <Widget>[
        _commandButton('播放忙音', () => _sendCommand('busy')),
        _commandButton('播放空号', () => _sendCommand('empty')),
      ],
    );
  }

  Widget _commandButton(String label, VoidCallback onTap) {
    return Pressable(
      onTap: onTap,
      pressedScale: 0.95,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
        decoration: BoxDecoration(
          color: _chip,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Text(label,
            style: const TextStyle(color: Colors.white, fontSize: 13)),
      ),
    );
  }

  Widget _buildAnswerRow() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        if (_status != 'in_call') ...<Widget>[
          _circleButton(
            CupertinoIcons.phone_fill,
            _green,
            _accept,
          ),
          const SizedBox(width: 64),
        ],
        _circleButton(
          CupertinoIcons.phone_down_fill,
          _red,
          _hangUp,
        ),
      ],
    );
  }

  Widget _circleButton(IconData icon, Color color, VoidCallback onTap) {
    return Pressable(
      onTap: onTap,
      pressedScale: 0.93,
      child: Container(
        width: 70,
        height: 70,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        child: Icon(icon, color: Colors.white, size: 32),
      ),
    );
  }
}