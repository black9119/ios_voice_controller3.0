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
      if (mounted) setState(() {});
      RbVoice.instance.logf('来电 ${_number}，开始预热');
      // 来电就开始预热麦克风引擎：把 VPIO 初始化提前到 Zego 枚举设备之前，
      // 避免接听瞬间两边抢 AVFCapture 全局锁导致闪退
      RbVoice.instance.prewarm();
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
    setState(() => _status = 'in_call');
    _startTimer();
    // 等麦克风引擎（含 VPIO）先就绪，最多等 1.5 秒；没就绪也继续，
    // 原生侧还有 3 秒兜底，绝不会把接听流程卡死
    final int warm = await RbVoice.instance
        .prewarm()
        .timeout(const Duration(milliseconds: 1500), onTimeout: () => 0);
    RbVoice.instance.logf('接听：预热结果 rate=$warm');
    RbVoice.instance.logFootprint('接听前');
    await _zego.send(<String, dynamic>{'type': 'accept'});
    RbVoice.instance.logf('接听：已发出 accept，开始推流');
    await _zego.startPublish(); // 推自己的麦克风流
    RbVoice.instance.logf('接听：推流流程结束');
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

  Future<void> _applyPreset(VoicePreset p) async {
    setState(() {
      Globals.presetId = p.id;
      if (!p.isOff) Globals.useNativeVoice = true;
    });
    await Globals.savePreset(p.id);
    final double semi = Globals.semiFor(p);
    await _zego.setNativeVoicePitch(semi); // 未接通时只是记住，接听推流后再补
    if (!mounted) return;
    setState(() {});
    _snack(p.isOff
        ? '已切回原声'
        : '${p.name} · ${semi >= 0 ? '+' : ''}${semi.toStringAsFixed(1)} 半音'
            '${_zego.isPublishing ? '' : '（接听后生效）'}');
  }

  Future<void> _openPresetPicker() async {
    final VoicePreset? picked = await showCupertinoModalPopup<VoicePreset>(
      context: context,
      builder: (BuildContext c) => _sheet(
        title: '变声预设',
        child: ListView(
          padding: EdgeInsets.zero,
          children: <Widget>[
            _sheetHeader('原声'),
            _presetTile(kVoicePresets[0]),
            _sheetHeader('男声'),
            ...kVoicePresets
                .where((VoicePreset p) => p.gender == 'male')
                .map(_presetTile),
            _sheetHeader('女声'),
            ...kVoicePresets
                .where((VoicePreset p) => p.gender == 'female')
                .map(_presetTile),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    if (picked == null) return;
    await _applyPreset(picked);
  }

  Future<void> _openVoicePicker() async {
    final String? picked = await showCupertinoModalPopup<String>(
      context: context,
      builder: (BuildContext c) => _sheet(
        title: '端侧 AI 音色',
        child: ListView(
          padding: EdgeInsets.zero,
          children: <Widget>[
            _voiceTile('', '原声（走 WSOLA 变调）'),
            ...Globals.voiceModels
                .map((List<String> m) => _voiceTile(m[0], m[1])),
            const Padding(
              padding: EdgeInsets.fromLTRB(18, 14, 18, 0),
              child: Text(
                '需 iOS 16+ 且模型已放进 Documents/rvc，否则自动回退 WSOLA',
                style: TextStyle(color: Color(0x66FFFFFF), fontSize: 11),
              ),
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    if (picked == null) return;
    await _selectRvcVoice(picked);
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

  Widget _presetTile(VoicePreset p) {
    final bool sel = Globals.presetId == p.id;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => Navigator.of(context).pop(p),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
        color: sel ? const Color(0x1F0A84FF) : Colors.transparent,
        child: Row(
          children: <Widget>[
            Text(
              p.name,
              style: const TextStyle(color: Colors.white, fontSize: 15),
            ),
            const Spacer(),
            if (!p.isOff)
              Text(
                '${p.f0Hz.toStringAsFixed(0)}Hz',
                style: const TextStyle(color: Color(0x66FFFFFF), fontSize: 12),
              ),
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

  Widget _voiceTile(String id, String label) {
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
              label,
              style: const TextStyle(color: Colors.white, fontSize: 15),
            ),
            const Spacer(),
            if (sel)
              const Icon(CupertinoIcons.checkmark,
                  color: Color(0xFF0A84FF), size: 16),
          ],
        ),
      ),
    );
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
    final double? result = await showCupertinoModalPopup<double>(
      context: context,
      builder: (BuildContext c) => Container(
        height: 220,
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
    final VoicePreset cur = Globals.currentPreset;
    final double semi = Globals.semiFor(cur);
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
              _pickerRow(label: '变声预设', value: cur.name, onTap: _openPresetPicker),
              const SizedBox(height: 5),
              Text(
                cur.isOff
                    ? '不变声，系统直采原声'
                    : '目标 ${cur.f0Hz.toStringAsFixed(0)}Hz · 我的 ${Globals.myBaseHz.toStringAsFixed(0)}Hz → ${semi >= 0 ? '+' : ''}${semi.toStringAsFixed(1)} 半音',
                style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 11),
              ),
              const SizedBox(height: 8),
              const Divider(color: Color(0x33FFFFFF), height: 1),
              const SizedBox(height: 8),
              _pickerRow(
                label: 'AI 音色',
                value: Globals.voiceModel.isEmpty
                    ? '原声（WSOLA）'
                    : Globals.voiceLabel(Globals.voiceModel),
                onTap: _openVoicePicker,
              ),
              const SizedBox(height: 10),
              Row(
                children: <Widget>[
                  _chipBox(
                    Globals.useNativeVoice ? '原生采集·已开' : '原生采集·关闭',
                    Globals.useNativeVoice,
                    _toggleNativeVoice,
                  ),
                  const SizedBox(width: 8),
                  _chipBox('降噪·$_denoiseText', Globals.denoiseOn, _toggleDenoise),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                Globals.useNativeVoice
                    ? (Globals.voiceModel.isEmpty
                        ? '接听即变声（WSOLA + 降噪）'
                        : '接听即 ${Globals.voiceLabel(Globals.voiceModel)}')
                    : '未开原生采集，接听听到的是原声',
                style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 11),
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

  Widget _pickerRow({
    required String label,
    required String value,
    required VoidCallback onTap,
  }) {
    return Pressable(
      onTap: onTap,
      pressedScale: 0.97,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: _chip,
          borderRadius: BorderRadius.circular(10),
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
            const SizedBox(width: 2),
            const Icon(CupertinoIcons.chevron_down,
                color: Color(0xFF0A84FF), size: 14),
          ],
        ),
      ),
    );
  }

  /// 选择端侧 AI 音色（iOS 16+ 且模型已导入才真正生效）
  Future<void> _selectRvcVoice(String id) async {
    setState(() {
      Globals.voiceModel = id;
      // 选音色必须同时开自定义采集，否则 Zego 用系统麦克风直采，
      // 变声链路根本没接上，听到的还是原声（v2 之前的坑）
      if (id.isNotEmpty) Globals.useNativeVoice = true;
    });
    await Globals.saveVoiceModel(id);
    // 选完立刻预热模型，别等到接听才编译
    if (id.isNotEmpty) RbVoice.instance.preload(id);
    if (!mounted) return;
    bool ok = false;
    if (_zego.isPublishing) {
      ok = await _zego.setVoiceModel(id);
    }
    if (!mounted) return;
    String msg;
    if (id.isEmpty) {
      msg = '已切回原声（WSOLA 变调）';
    } else if (!_zego.isPublishing) {
      msg = '已选择 ${Globals.voiceLabel(id)}，重新接听后生效';
    } else if (ok) {
      msg = '${Globals.voiceLabel(id)} 模型已装载，实时生效';
    } else {
      msg = '${Globals.voiceLabel(id)} 未装载：需 iOS 16+ 且模型放进 Documents/rvc';
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _toggleNativeVoice() async {
    final bool next = !Globals.useNativeVoice;
    setState(() {
      Globals.useNativeVoice = next;
    });
    if (_zego.isPublishing) {
      await _zego.setNativeVoicePitch(next ? Globals.nativeVoicePitch : 0.0);
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(next ? '原生变声已开启，重新接听后生效' : '原生变声已关闭'),
        duration: const Duration(seconds: 2),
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