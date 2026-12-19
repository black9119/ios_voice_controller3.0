import 'dart:convert';
import 'dart:io' show File, Platform;
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

/// 一条通话记录
class CallRecord {
  final String id;
  final String number;
  final int time; // 毫秒时间戳
  final int duration; // 通话秒数
  final bool answered; // 是否接通
  final String direction; // out: 我拨出 / in: 我接入

  const CallRecord({
    required this.id,
    required this.number,
    required this.time,
    required this.duration,
    required this.answered,
    required this.direction,
  });

  factory CallRecord.fromMap(Map<String, dynamic> m) {
    return CallRecord(
      id: (m['id'] ?? '').toString(),
      number: (m['number'] ?? '').toString(),
      time: int.tryParse((m['time'] ?? 0).toString()) ?? 0,
      duration: int.tryParse((m['duration'] ?? 0).toString()) ?? 0,
      answered: m['answered'] == true,
      direction: (m['direction'] ?? 'out').toString(),
    );
  }

  Map<String, dynamic> toMap() {
    return <String, dynamic>{
      'id': id,
      'number': number,
      'time': time,
      'duration': duration,
      'answered': answered,
      'direction': direction,
    };
  }
}

/// 一条变声预设。
///
/// 数值来自 Windows 端调音台「20 条预设」的素材定标（每个角色 5 个说话人、
/// 每人均匀抽取、合计 60 秒，自相关 + YIN + HPS 三路估计），存的是
/// **绝对目标基频**，不是相对半音：同样一条「少女 A」，男声和女声用起来
/// 需要的半音数完全不同。
class VoicePreset {
  final String id;
  final String name;
  final String gender; // male / female / none
  final double f0Hz; // 目标基频，0 表示不变声

  const VoicePreset(this.id, this.name, this.gender, this.f0Hz);

  bool get isOff => f0Hz <= 0;
}

const List<VoicePreset> kVoicePresets = <VoicePreset>[
  VoicePreset('off', '原声（关闭变声）', 'none', 0),
  // ---- 男声 10 条 ----
  VoicePreset('m_old_1', '老年男声 A', 'male', 113.6),
  VoicePreset('m_old_2', '老年男声 B', 'male', 104.4),
  VoicePreset('m_mid_1', '中年男声 A', 'male', 142.1),
  VoicePreset('m_mid_2', '中年男声 B', 'male', 130.5),
  VoicePreset('m_young_1', '青年男声 A', 'male', 156.3),
  VoicePreset('m_young_2', '青年男声 B', 'male', 143.5),
  VoicePreset('m_boy_1', '少年男声 A', 'male', 181.8),
  VoicePreset('m_boy_2', '少年男声 B', 'male', 167.0),
  VoicePreset('m_extra_1', '低沉磁性', 'male', 119.9),
  VoicePreset('m_extra_2', '硬朗播音', 'male', 144.4),
  // ---- 女声 10 条 ----
  VoicePreset('f_old_1', '老年女声 A', 'female', 175.5),
  VoicePreset('f_old_2', '老年女声 B', 'female', 161.2),
  VoicePreset('f_mid_1', '中年女声 A', 'female', 219.4),
  VoicePreset('f_mid_2', '中年女声 B', 'female', 201.5),
  VoicePreset('f_young_1', '青年女声 A', 'female', 241.3),
  VoicePreset('f_young_2', '青年女声 B', 'female', 221.6),
  VoicePreset('f_girl_1', '少女 A', 'female', 280.8),
  VoicePreset('f_girl_2', '少女 B', 'female', 257.9),
  VoicePreset('f_extra_1', '御姐', 'female', 201.9),
  VoicePreset('f_extra_2', '甜妹', 'female', 254.5),
];

/// 下拉里的展示顺序：除「原声」外的 20 个音色整表打乱。
/// 用固定种子，保证每次冷启动顺序一致（不会今天一个样、明天一个样）。
/// 只改展示顺序，presetId 仍是 id，变声参数完全不受影响。
final List<VoicePreset> kVoicePresetOrder = <VoicePreset>[
  kVoicePresets.first,
  ...(List<VoicePreset>.from(
    kVoicePresets.where((VoicePreset p) => !p.isOff),
  )..shuffle(math.Random(20261203))),
];

class Globals {
  // ======== Zego 配置 ========
  static const int zegoAppId = 491443522;
  static const String zegoAppSign =
      'f141828e865741eb46cccf86fb4667b5d808e4e02be0f214dcdcfbe622db4204';
  static const String zegoRoomId = '123456';

  // ======== 2.0 原生变声（自定义采集 + WSOLA） ========
  static bool useNativeVoice = false;
  static double nativeVoicePitch = 8.0; // 半音，+8 约等于男声变女声

  // ======== 变声预设（20 条，与 Win 端调音台同一套数值） ========
  /// 当前预设 id，'off' 表示不变声
  static String presetId = 'off';

  /// 我的基频（Hz）：预设存的是绝对目标音高，要按自己的嗓音换算成半音
  static double myBaseHz = 125.0;

  /// 预设微调（半音，±3）
  static double presetOffset = 0.0;

  /// 降噪：默认开，等级 0 轻 / 1 标准 / 2 强
  static bool denoiseOn = true;
  static int denoiseLevel = 1;

  static const String _kPresetId = 'voice_preset_id';
  static const String _kPresetOffset = 'voice_preset_offset';
  static const String _kMyBase = 'voice_my_base';
  static const String _kDenoiseOn = 'voice_denoise_on';
  static const String _kDenoiseLevel = 'voice_denoise_level';

  static VoicePreset get currentPreset {
    for (final VoicePreset p in kVoicePresets) {
      if (p.id == presetId) return p;
    }
    return kVoicePresets.first;
  }

  /// 目标音高 f0 在我的嗓音上对应几个半音（±12 是 WSOLA 的极限）
  static double semiFor(VoicePreset p) {
    if (p.f0Hz <= 0) return 0.0;
    final double raw =
        12.0 * (math.log(p.f0Hz / myBaseHz) / math.log(2.0)) + presetOffset;
    final double clamped = raw.clamp(-12.0, 12.0).toDouble();
    // WSOLA 只改音高不改音色：±3 半音以内过一遍 Opus/AAC 编码，人耳几乎分不出，
    // 表现就是「选了跟没选一样」。同方向偏移不足 4 半音时兜底到 4 半音，
    // 保证 20 条预设每条都能听出区别（方向不变，不会把男声变女声）。
    if (clamped.abs() < 4.0) {
      return clamped.isNegative ? -4.0 : 4.0;
    }
    return clamped;
  }

  /// 依据当前所选端侧音色 / 变声预设，重算是否走「自定义采集 + 端侧变声」链路。
  static void recomputeUseNativeVoice() {
    useNativeVoice = voiceModel.isNotEmpty || presetId != 'off';
  }

  static Future<void> savePreset(String id) async {
    presetId = id;
    nativeVoicePitch = semiFor(currentPreset);
    recomputeUseNativeVoice();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPresetId, id);
  }

  static Future<void> saveMyBase(double hz) async {
    if (hz < 60) hz = 60;
    if (hz > 400) hz = 400;
    myBaseHz = hz;
    nativeVoicePitch = semiFor(currentPreset);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kMyBase, hz);
  }

  static Future<void> savePresetOffset(double semi) async {
    presetOffset = semi.clamp(-3.0, 3.0).toDouble();
    nativeVoicePitch = semiFor(currentPreset);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kPresetOffset, presetOffset);
  }

  static Future<void> saveDenoise(bool on, int level) async {
    denoiseOn = on;
    denoiseLevel = level;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kDenoiseOn, on);
    await prefs.setInt(_kDenoiseLevel, level);
  }

  // ======== 端侧 RVC 音色 ========
  /// v39：整表清空。RVC 单句要凑满 2.32 秒才出音，实时通话里没法对话，
  /// 这 20 条既没有可用模型、又会让用户以为在变声，全部下架。
  /// 原生 RbRvc 代码保留，但 UI 不再产生任何非 ll_ 的 id，走不到。
  static const List<List<String>> voiceModels = <List<String>>[];

  /// 当前音色 id，空字符串 = 不启用 RVC（走 WSOLA 变调）
  static String voiceModel = '';
  static const String _kVoiceModel = 'voice_model';
  /// 一次性迁移标记：老版本默认音色是 RVC 大模型，在 3GB 机型上装不进内存
  static const String _kLlvcMigrated = 'llvc_migrated_v1';

  // ======== LLVC 音色（id 以 ll_ 开头，走 26ms 一块的神经变声） ========
  /// 模型文件：assets/llvc/llvc_<id>_16k.onnx（打进包），
  /// 也可放 Documents/rvc/<id>.onnx 覆盖（换音色不用重装）。
  ///
  /// v40：只留三条，按年龄/性别重命名并随包发布。
  ///   ll_true_voice  真声级（原 ll_f8312 基线）
  ///   ll_mid_male    中年男声
  ///   ll_old_female  老年女声
  /// 模型文件同名：assets/llvc/llvc_<short>_16k.onnx。
  /// 旧 24k / RVC / v08-v11-v18 旧命名全部下架。
  /// v41：六个「年龄 × 性别」槽位全部换成 AISHELL-3 干净语料重训版
  /// （底噪 −46 ~ −74dB，旧 THCHS 版同口径只有 −52 ~ −59dB），真声级保留。
  ///   ll_youth_male   青年男声
  ///   ll_mid_male     中年男声
  ///   ll_old_male     老年男声
  ///   ll_youth_female 青年女声
  ///   ll_mid_female   中年女声
  ///   ll_old_female   老年女声
  static const List<List<String>> llvcVoiceModels = <List<String>>[
    <String>['ll_true_voice', '真声级'],
    <String>['ll_youth_male', '青年男声'],
    <String>['ll_mid_male', '中年男声'],
    <String>['ll_old_male', '老年男声'],
    <String>['ll_youth_female', '青年女声'],
    <String>['ll_mid_female', '中年女声'],
    <String>['ll_old_female', '老年女声'],

    // ======== v45：批量扩展音色（24 个，供挑选用）=======
    // id 规则：ll_x_<音色><三位目标基频>，原生侧靠 id 后缀解析目标基频，
    // 模型按音色字母别名复用（m→中年男、f→中年女、om→老年男、of→老年女），
    // 不额外打包模型，安装体积不变。
    // 取值区间 135~305Hz：WSOLA 单次移调上限 ±9 半音，低于 130 会被限幅、
    // 两档塌成同一个音高（实测 98/110 都落到 129Hz），所以下限卡在 135。
    <String>['ll_x_m135', '男·极低 135Hz'],
    <String>['ll_x_m148', '男·低沉 148Hz'],
    <String>['ll_x_m160', '男·厚实 160Hz'],
    <String>['ll_x_m172', '男·标准 172Hz'],
    <String>['ll_x_m185', '男·偏亮 185Hz'],
    <String>['ll_x_m200', '男·明亮 200Hz'],
    <String>['ll_x_m215', '男·清亮 215Hz'],
    <String>['ll_x_f205', '女·低沉 205Hz'],
    <String>['ll_x_f222', '女·暖声 222Hz'],
    <String>['ll_x_f235', '女·柔和 235Hz'],
    <String>['ll_x_f248', '女·清亮 248Hz'],
    <String>['ll_x_f268', '女·甜声 268Hz'],
    <String>['ll_x_f285', '女·少女 285Hz'],
    <String>['ll_x_f305', '女·高音 305Hz'],
    <String>['ll_x_om138', '老男·苍老 138Hz'],
    <String>['ll_x_om152', '老男·沙哑 152Hz'],
    <String>['ll_x_om168', '老男·低沉 168Hz'],
    <String>['ll_x_om182', '老男·厚声 182Hz'],
    <String>['ll_x_om196', '老男·偏亮 196Hz'],
    <String>['ll_x_of198', '老女·苍老 198Hz'],
    <String>['ll_x_of215', '老女·沙声 215Hz'],
    <String>['ll_x_of232', '老女·柔老 232Hz'],
    <String>['ll_x_of255', '老女·清老 255Hz'],
    <String>['ll_x_of300', '老女·尖细 300Hz'],
  ];

  /// v40：通话免提（扬声器）状态。A/B 端共享，接听推流后按这个状态重设路由，
  /// 避免「呼叫中就点了免提，对方一接通又被 startPublish 强制打回听筒」。
  static bool speakerOn = false;

  /// 是否启用系统 VPIO（VoiceProcessingIO）。
  ///
  /// 关：Zego 自己的播放正常出声，但没有硬件回声消除；
  /// 开：有 AEC，但真机上 VPIO 会独占 I/O，Zego 播放虽然 Playing 却一声不响。
  /// 先关掉保证"能听见对方"，回声另行处理。
  static const bool vpioEnabled = false;

  /// 耳返：通话中把自己变声后的声音放给自己听（对方的声音仍然由 Zego 播）。
  /// 默认关闭——外放时会啸叫，要么戴耳机再开，要么就一直关着。
  static bool sidetoneEnabled = false;

  /// 耳返音量（0~1.5）
  static double sidetoneVolume = 0.6;
  /// LLVC 输出增益覆盖：0 = 用模型自带默认（16k 1.30 / 24k 1.10）。
  /// 真机上调音量走这个，改完立刻生效，不用重编。
  static double llvcGain = 0.0;

  /// 这个音色是不是走 LLVC（原生按前缀选引擎，Dart 侧只用来分组显示）
  static bool isLlvc(String id) => id.startsWith('ll_');

  /// v35：这条 RVC 音色是否装了 T=32 小块模型（<id>_gen_T32.onnx，约 0.32s 一块）。
  /// 只有带 T32 的 RVC 才允许进实时通话；没有的仍按老逻辑收敛到 LLVC。
  /// 原生 RbRvc 的沙盒目录固定是 Documents/rvc/，iOS 下 HOME 即 App 容器根目录。
  static bool hasFastRvc(String id) {
    if (id.isEmpty || isLlvc(id)) return false;
    final String? home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return false;
    return File('$home/Documents/rvc/${id}_gen_T32.onnx').existsSync();
  }

  static String voiceLabel(String id) {
    for (final List<String> m in voiceModels) {
      if (m[0] == id) return m[1];
    }
    for (final List<String> m in llvcVoiceModels) {
      if (m[0] == id) return m[1];
    }
    return '原声';
  }

  // ======== 隐藏入口口令 ========
  static const String secretCode = '999999999';

  // ======== 运行状态 ========
  static String currentRole = ''; // 'A' / 'B' / ''
  static String currentPort = '副号';

  static const List<String> ports = <String>['副号', '主号', '号码 3', '号码 4'];

  // ======== 存储键 ========
  static const String _kRole = 'device_role';
  static const String _kPort = 'device_port';
  static const String _kRecords = 'call_records';
  static const String _kEffectPrefix = 'voice_effect_';
  static const String _kSelectedEffect = 'voice_selected_effect';

  static Future<void> loadConfig() async {
    final prefs = await SharedPreferences.getInstance();
    currentRole = prefs.getString(_kRole) ?? '';
    currentPort = prefs.getString(_kPort) ?? '副号';
    if (!ports.contains(currentPort)) currentPort = '副号';
    voiceModel = prefs.getString(_kVoiceModel) ?? '';
    // 变声预设 / 我的基频 / 微调 / 降噪
    presetId = prefs.getString(_kPresetId) ?? 'off';
    // 一次性迁移到 LLVC。老版本默认音色是 RVC（hub.onnx 378MB + gen 116MB），
    // 在 iPhone XR 这种 3GB 机型上装载完 footprint 顶到 1.5GB 以上，被系统
    // jetsam 直接杀掉——表现就是未接听闪退、白屏。只迁一次，之后用户自己
    // 选回 RVC 也允许，原生侧有内存闸门兜底。
    final bool llvcMigrated = prefs.getBool(_kLlvcMigrated) ?? false;
    if (!llvcMigrated && !isLlvc(voiceModel)) {
      voiceModel = llvcVoiceModels.first[0];
      presetId = 'off'; // LLVC 自带目标基频，别再叠加 WSOLA 变调
      await prefs.setString(_kVoiceModel, voiceModel);
      await prefs.setString(_kPresetId, presetId);
      await prefs.setBool(_kLlvcMigrated, true);
    }
    // v40：旧 id 映射到按年龄/性别重命名后的新 id，老用户升级后音色不丢。
    const Map<String, String> legacyIds = <String, String>{
      'll_f8312': 'll_true_voice',
      'll_v08': 'll_true_voice',
      'll_v11': 'll_mid_male',
      'll_v18': 'll_old_female',
    };
    final String? mapped = legacyIds[voiceModel];
    if (mapped != null) {
      voiceModel = mapped;
      await prefs.setString(_kVoiceModel, voiceModel);
    }
    // v40：本地存着的音色如果已不在表里（旧 ll_ssb1050、ll_01~04 或 RVC 01~20），
    // 直接落回原声，避免「显示原声却还去装一个包里没有的模型」。
    final bool known = voiceModel.isEmpty ||
        voiceModels.any((List<String> m) => m[0] == voiceModel) ||
        llvcVoiceModels.any((List<String> m) => m[0] == voiceModel);
    if (!known) {
      voiceModel = '';
      await prefs.setString(_kVoiceModel, voiceModel);
    }
    final double? base = prefs.getDouble(_kMyBase);
    myBaseHz = (base != null && base >= 60 && base <= 400) ? base : 125.0;
    presetOffset =
        (prefs.getDouble(_kPresetOffset) ?? 0.0).clamp(-3.0, 3.0).toDouble();
    denoiseOn = prefs.getBool(_kDenoiseOn) ?? true;
    final int lv = prefs.getInt(_kDenoiseLevel) ?? 1;
    denoiseLevel = lv < 0 ? 0 : (lv > 2 ? 2 : lv);
    nativeVoicePitch = semiFor(currentPreset);
    // 2.0：只要上次选过端侧音色或变声预设，冷启动也直接走
    // 「自定义采集 + 端侧变声」；否则会退化成 Zego 系统麦克风直采，听到的是原声。
    recomputeUseNativeVoice();
  }

  static Future<void> saveVoiceModel(String id) async {
    voiceModel = id;
    recomputeUseNativeVoice();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kVoiceModel, id);
  }

  static Future<void> loadRole() async {
    final prefs = await SharedPreferences.getInstance();
    currentRole = prefs.getString(_kRole) ?? '';
  }

  static Future<void> saveRole(String role) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kRole, role);
    currentRole = role;
  }

  static Future<void> savePort(String port) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPort, port);
    currentPort = port;
  }

  // ======== 通话记录 ========
  static Future<String> addCallRecord(
    String number, {
    bool answered = false,
    String direction = 'out',
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final List<String> list = prefs.getStringList(_kRecords) ?? <String>[];
    final int now = DateTime.now().millisecondsSinceEpoch;
    final String id = now.toString();
    final CallRecord record = CallRecord(
      id: id,
      number: number,
      time: now,
      duration: 0,
      answered: answered,
      direction: direction,
    );
    list.insert(0, jsonEncode(record.toMap()));
    await prefs.setStringList(_kRecords, list);
    return id;
  }

  static Future<void> updateCallRecord(
    String id, {
    int? duration,
    bool? answered,
  }) async {
    if (id.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final List<String> list = prefs.getStringList(_kRecords) ?? <String>[];
    bool changed = false;
    for (int i = 0; i < list.length; i++) {
      final Map<String, dynamic>? map = _tryParse(list[i]);
      if (map == null) continue;
      if ((map['id'] ?? '').toString() != id) continue;
      if (duration != null) map['duration'] = duration;
      if (answered != null) map['answered'] = answered;
      list[i] = jsonEncode(map);
      changed = true;
      break;
    }
    if (changed) await prefs.setStringList(_kRecords, list);
  }

  static Future<List<CallRecord>> loadRecords() async {
    final prefs = await SharedPreferences.getInstance();
    final List<String> list = prefs.getStringList(_kRecords) ?? <String>[];
    final List<CallRecord> result = <CallRecord>[];
    for (final String raw in list) {
      Map<String, dynamic>? map = _tryParse(raw);
      if (map == null) {
        // 兼容最老的 "号码|时间戳|时长|未接" 格式
        final List<String> parts = raw.split('|');
        if (parts.length >= 4) {
          map = <String, dynamic>{
            'id': parts[1],
            'number': parts[0],
            'time': int.tryParse(parts[1]) ?? 0,
            'duration': int.tryParse(parts[2]) ?? 0,
            'answered': parts[3] != '1',
            'direction': 'out',
          };
        }
      }
      if (map == null) continue;
      result.add(CallRecord.fromMap(map));
    }
    return result;
  }

  static Future<void> clearRecords() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kRecords, <String>[]);
  }

  static Map<String, dynamic>? _tryParse(String raw) {
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 兼容旧代码调用
  static Future<void> saveCallRecord(
    String number,
    int seconds,
    bool isMissed,
  ) async {
    final String id =
        await addCallRecord(number, direction: 'out', answered: !isMissed);
    await updateCallRecord(id, duration: seconds, answered: !isMissed);
  }

  // ======== 变声音调（微调） ========
  static Future<double> loadEffect(int index) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getDouble('$_kEffectPrefix$index') ?? 0.0;
  }

  static Future<void> saveEffect(int index, double pitch) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('$_kEffectPrefix$index', pitch);
  }

  static Future<List<double>> loadEffects() async {
    final List<double> values = <double>[];
    for (int i = 0; i < 4; i++) {
      values.add(await loadEffect(i));
    }
    return values;
  }

  static Future<void> saveEffects(List<double> values) async {
    for (int i = 0; i < values.length; i++) {
      await saveEffect(i, values[i]);
    }
  }

  static Future<int> loadSelectedEffect() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_kSelectedEffect) ?? 0;
  }

  static Future<void> saveSelectedEffect(int index) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kSelectedEffect, index);
  }

  // ======== 格式化工具 ========
  static String formatDuration(int seconds) {
    final int m = seconds ~/ 60;
    final int s = seconds % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  static String formatRecordTime(int millis) {
    final DateTime dt = DateTime.fromMillisecondsSinceEpoch(millis);
    final DateTime now = DateTime.now();
    final DateTime today = DateTime(now.year, now.month, now.day);
    final DateTime day = DateTime(dt.year, dt.month, dt.day);
    final int diff = today.difference(day).inDays;
    String two(int v) => v.toString().padLeft(2, '0');
    if (diff <= 0) return '${two(dt.hour)}:${two(dt.minute)}';
    if (diff == 1) return '昨天';
    if (diff < 7) {
      const List<String> week = <String>[
        '星期一',
        '星期二',
        '星期三',
        '星期四',
        '星期五',
        '星期六',
        '星期日',
      ];
      return week[dt.weekday - 1];
    }
    return '${two(dt.month)}/${two(dt.day)}';
  }
}
