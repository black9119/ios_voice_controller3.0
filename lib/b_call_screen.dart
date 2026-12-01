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
  final List<String> _voiceNames = <String>[
    '原声',
    '老年男人',
    '老年女人',
    '中年男',
    '中年女',
    '小孩男',
    '小孩女',
  ];
  final List<String> _effectNames = <String>['效果1', '效果2', '效果3', '效果4'];

  /// 只用真正会改音色的预设（男女变童声）
  ///
  /// 官方文档里 Ethereal(空灵) 属于"音色变换"且会顺带改写混响/回声参数，
  /// FemaleFresh(清新女声) / MaleMagnetic(磁性男声) 属于"房间美声"，
  /// 这三类基本不改音高，听感就是"有回音但没变声"，所以人设一律走音调参数。
  final Map<String, ZegoVoiceChangerPreset> _voiceMap =
      <String, ZegoVoiceChangerPreset>{
    '原声': ZegoVoiceChangerPreset.None,
    '中年女': ZegoVoiceChangerPreset.MenToWomen,
    '老年女人': ZegoVoiceChangerPreset.Falsetto,
    '小孩男': ZegoVoiceChangerPreset.MenToChild,
    '小孩女': ZegoVoiceChangerPreset.WomenToChild,
  };

  /// 人设音调：-12 ~ 12，负值压低沉、正值抬尖，0 为原声
  /// 男女要能听出来，靠的是正负号拉开：男性全部负值、女性全部正值
  final Map<String, double> _voicePitchMap = <String, double>{
    '老年男人': -3.0,
    '中年男': -1.0,
  };

  /// 效果1~4 的默认音调（-12 ~ 12，0 为原声）
  static const List<double> _defaultPitches = <double>[-6.0, -3.0, 3.0, 6.0];


  // idle 等待来电 / ringing 来电中 / in_call 通话中
  String _status = 'idle';
  String _number = '';
  String _recordId = '';
  int _seconds = 0;
  Timer? _timer;

  int _selectedVoice = 0;
  int _selectedEffect = 0;
  List<double> _pitches = List<double>.from(_defaultPitches);

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    _zego.onSignalReceived = _onSignal;
    await _zego.loginRoom('B_User');
    final List<double> saved = await Globals.loadEffects();
    for (int i = 0; i < _pitches.length && i < saved.length; i++) {
      // 1.0 是旧版本写下的"无变化"默认值，换成有明显效果的默认音调
      if (saved[i] != 1.0) _pitches[i] = saved[i];
    }
    _selectedEffect = await Globals.loadSelectedEffect();
    // 上次选过的音色进页面就预热，接听那一刻直接是变声后的声音
    if (Globals.voiceModel.isNotEmpty) {
      RbVoice.instance.preload(Globals.voiceModel);
    }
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
    await AudioManager().stop(); // 先停铃声，再开麦
    setState(() => _status = 'in_call');
    _startTimer();
    await _zego.send(<String, dynamic>{'type': 'accept'});
    await _zego.startPublish(); // 推自己的麦克风流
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

  Future<void> _selectVoice(int index) async {
    setState(() => _selectedVoice = index);
    final String name = _voiceNames[index];
    final ZegoVoiceChangerPreset? preset = _voiceMap[name];
    if (preset != null) {
      // 未接通时只是记住，接听推流后会自动补设
      await _zego.applyVoicePreset(preset);
      return;
    }
    final double? pitch = _voicePitchMap[name];
    if (pitch != null) {
      await _zego.applyVoicePitch(pitch);
    }
  }

  Future<void> _selectEffect(int index) async {
    setState(() => _selectedEffect = index);
    await Globals.saveSelectedEffect(index);
    await _zego.applyVoicePitch(_pitches[index]);
  }

  Future<void> _openFineTune() async {
    double value = _pitches[_selectedEffect];
    final double? result = await showDialog<double>(
      context: context,
      builder: (BuildContext context) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setLocal) {
            return AlertDialog(
              backgroundColor: _panel,
              title: Text(
                '微调 ${_effectNames[_selectedEffect]}',
                style: const TextStyle(color: Colors.white, fontSize: 16),
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    value.toStringAsFixed(2),
                    style: const TextStyle(color: Colors.white, fontSize: 22),
                  ),
                  Slider(
                    value: value,
                    min: -12.0,
                    max: 12.0,
                    divisions: 48,
                    activeColor: const Color(0xFF0A84FF),
                    onChanged: (double v) {
                      setLocal(() => value = v);
                    },
                  ),
                  const Text(
                    '音调越低越低沉，越高越尖细',
                    style: TextStyle(color: _grey, fontSize: 12),
                  ),
                ],
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消',
                      style: TextStyle(color: _grey, fontSize: 14)),
                ),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(value),
                  child: const Text('确定',
                      style: TextStyle(color: Color(0xFF0A84FF), fontSize: 14)),
                ),
              ],
            );
          },
        );
      },
    );
    if (result == null) return;
    _pitches[_selectedEffect] = result;
    await Globals.saveEffect(_selectedEffect, result);
    await _zego.applyVoicePitch(result);
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _saveAll() async {
    await Globals.saveEffects(_pitches);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('微调已保存，长期生效')),
    );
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
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
          child: Column(
            children: <Widget>[
              const Text(
                '变声与指令面板',
                style: TextStyle(color: Colors.white, fontSize: 15),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: List<Widget>.generate(_voiceNames.length, (int i) {
                  return _chipBox(
                    _voiceNames[i],
                    _selectedVoice == i,
                    () => _selectVoice(i),
                  );
                }),
              ),
              const Divider(color: Color(0x33FFFFFF), height: 22),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: List<Widget>.generate(_effectNames.length, (int i) {
                  return _chipBox(
                    _effectNames[i],
                    _selectedEffect == i,
                    () => _selectEffect(i),
                  );
                }),
              ),
              const SizedBox(height: 10),
              const Divider(color: Color(0x33FFFFFF), height: 22),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  _chipBox(
                    '原声',
                    Globals.voiceModel.isEmpty,
                    () => _selectRvcVoice(''),
                  ),
                  ...Globals.voiceModels.map(
                    (List<String> m) => _chipBox(
                      m[1],
                      Globals.voiceModel == m[0],
                      () => _selectRvcVoice(m[0]),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                '选音色 = 自动开启原生采集（iOS 16+ 且模型在 Documents/rvc）',
                style: TextStyle(color: Color(0x66FFFFFF), fontSize: 10),
              ),
              const SizedBox(height: 6),
              Row(
                children: <Widget>[
                  _chipBox(
                    Globals.useNativeVoice ? '原生采集·已开' : '原生采集·关闭',
                    Globals.useNativeVoice,
                    _toggleNativeVoice,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      Globals.useNativeVoice
                          ? (Globals.voiceModel.isEmpty
                              ? '接听即变调（WSOLA）'
                              : '接听即 ${Globals.voiceLabel(Globals.voiceModel)}')
                          : '系统直采，听到的是原声',
                      style: const TextStyle(
                        color: Color(0x99FFFFFF),
                        fontSize: 11,
                      ),
                    ),
                  ),
                ],
              ),              const SizedBox(height: 12),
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