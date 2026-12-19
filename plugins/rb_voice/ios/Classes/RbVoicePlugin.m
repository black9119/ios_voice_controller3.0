#import "RbVoicePlugin.h"

#import "RbRvc.h"
#import "RbLlvc.h"
#import "rb_wsola.h"
#import "rb_ns.h"

#import <AVFoundation/AVFoundation.h>
#import <Flutter/Flutter.h>
#import <mach/mach.h>
#include <stdarg.h>
#include <math.h>
#include <unistd.h>

// v20：变声不再自建 AVAudioEngine，改成挂到 Zego 自己的采集处理回调上。
// 这里刻意不 import Zego 头文件、也不加 pod 依赖：
//   rb_voice 一旦声明依赖 zego_express_engine，CocoaPods 会直接报
//   "Pods-Runner has transitive dependencies that include statically linked binaries"。
// 而我们用到的全是 Objective-C 消息（取 sharedEngine、设 handler、开关采集处理），
// 运行时用 objc_msgSend 调就够，编译期不需要任何 Zego 符号。
#import <objc/message.h>
#import <objc/runtime.h>

#define RB_FRAME_OUT 960 // 20ms @48k，Zego 自定义采集的标准帧长
#define RB_WORK_CHUNK 4800
/// LLVC 预灌水位：80ms @48k。原来 120ms，实测 RTF 平均 0.25、偶尔峰值 240ms，
/// 120+100 两层缓冲叠起来通话延迟太明显，压到 80ms 仍然扛得住常规抖动。
#define RB_LLVC_PRIME 3840

// ---------------- 落盘日志（闪退后还能捞回来） ----------------
// 真机闪退时 syslog 常常来不及抓，所以同时写一份到沙盒
// Documents/rvc/voice.log，事后用 AFC 直接拉文件。

static NSString *rb_log_file_path(void) {
  static NSString *path = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSArray<NSString *> *dirs =
        NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docs = dirs.firstObject;
    if (docs.length == 0) return;
    NSString *dir = [docs stringByAppendingPathComponent:@"rvc"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
    path = [dir stringByAppendingPathComponent:@"voice.log"];
  });
  return path;
}

static void rb_flog(NSString *fmt, ...) {
  va_list args;
  va_start(args, fmt);
  NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
  va_end(args);

  NSLog(@"[RbLog] %@", msg);

  NSString *path = rb_log_file_path();
  if (path.length == 0) return;
  NSDateFormatter *df = [[NSDateFormatter alloc] init];
  df.dateFormat = @"HH:mm:ss.SSS";
  NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                                              [df stringFromDate:[NSDate date]], msg];
  NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
  FILE *f = fopen(path.fileSystemRepresentation, "a");
  if (f) {
    fwrite(data.bytes, 1, data.length, f);
    fclose(f);
  }
}

static void rb_uncaught_handler(NSException *e) {
  rb_flog(@"!!! 未捕获异常 name=%@ reason=%@", e.name, e.reason);
  rb_flog(@"!!! 堆栈 %@", e.callStackSymbols);
}

/// 当前进程的物理内存占用（MB）。iPhone XR 这类 3GB 机型的进程上限约 1.4GB。
static double rb_footprint_mb(void) {
  struct task_vm_info vm;
  mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &cnt) == KERN_SUCCESS)
    return (double)vm.phys_footprint / 1048576.0;
  return 0.0;
}

/// 端侧 RVC 装载后的内存闸门。留 500MB 给 Zego 推流、VPIO、界面和 Flutter，
/// 剩下的才是模型的预算；超过就不再抱着它，宁可回退 WSOLA。
#define RB_MEM_GUARD_MB 900.0

/// 打内存占用，用来判断是不是被系统 jetsam 杀掉（iPhone XR 只有 3GB）
static void rb_log_footprint(NSString *tag) {
  rb_flog(@"内存%@ footprint=%.0fMB（iPhone XR 可用上限约 1.4GB）", tag, rb_footprint_mb());
}

@interface RbVoicePlugin ()
- (void)handleFloats:(const float *)src frames:(int)frames;
- (BOOL)startEngineWithSessionSetup:(BOOL)doSessionSetup;
- (void)teardownEngineKeepModel;
- (BOOL)startInlineEngine;
- (void)pushInlineOutput:(const float *)src count:(int)n;
- (int)popInlineOutput:(int16_t *)dst count:(int)n;
@end

static int rb_perm_int(void) {
  AVAudioSessionRecordPermission p = [AVAudioSession sharedInstance].recordPermission;
  // 注意：这几个枚举值本身就是四字符码（'grnt'/'deny'/'undt'），
  // 直接 (int) 打到日志里就是 1735552628 这种"垃圾值"，看不出是已授权。
  if (p == AVAudioSessionRecordPermissionGranted) return 2;
  if (p == AVAudioSessionRecordPermissionDenied) return 1;
  return 0;
}

@implementation RbVoicePlugin {
  FlutterMethodChannel *_channel;
  AVAudioEngine *_engine;
  rb_wsola *_shifter;
  BOOL _running;
  BOOL _loggedFirstBuf;
  double _pitch;
  int16_t *_in16;
  int16_t *_out16;
  float *_nsBuf;        // 降噪后的浮点帧，WSOLA / RVC 共用
  rb_ns *_ns;           // 降噪上下文：升调会把底噪一起抬起来，必须先在源头压掉
  int _nsOn;
  int _nsLevel;
  int _cap;
  int _sampleRate;

  // ---- RVC 端侧变声（iOS 16+ 且模型存在才启用，否则回退 WSOLA）----
  rb_rvc *_rvc;
  BOOL _rvcReady;
  // ---- LLVC 端侧变声（音色 id 以 ll_ 开头时走这条，26ms 一块、约 35ms 延迟）----
  rb_llvc *_llvc;
  BOOL _llvcReady;
  /// 预灌完成标记：没攒够缓冲前只喂不吃，避免一上来就断
  BOOL _llvcPrimed;
  /// 上次打性能日志时的块数，每 128 块（约 3.3 秒）打一次
  int _llvcLoggedBlocks;
  /// 运行期增益覆盖（0=用模型自带的：16k 1.30 / 24k 1.10）
  float _llvcGain;
  /// 采集电平累计（每 3 秒结算一次）
  double _inSumSq;
  int _inN;
  /// LLVC 输出电平累计（跟着 3.3 秒那行一起结算）
  double _outSumSq;
  int _outN;
  /// LLVC 输入电平归一增益（慢速，约 2 秒时间常数）
  double _agcGain;
  /// 是否启用系统 VPIO（AEC）。关掉就等于放弃回声消除，但能换回正常播放。
  BOOL _vpioWanted;

  // ---- 耳返：把处理完(变声后)的 PCM 直接在本机播出来 ----
  AVAudioPlayerNode *_selfPlayer;   // 自己的变声结果（只有开耳返时才挂）
  AVAudioPlayer *_probePlayer;      // 自检音：独立播放器，不依赖采集引擎
  AVAudioFormat *_playFmt;
  BOOL _sidetoneOn;
  float _sidetoneVolume;
  int _sidPending;                 // 已排进播放器还没播完的帧数，用来兜住积压
  dispatch_source_t _sessionWatch;  // 会话看门狗：别人把会话切走就抢回来
  int _engineRestartFails;          // 引擎连续拉不起来次数（超过就整体重建）
  NSTimeInterval _lastRepairAt;     // 上次抢回会话的时间（做指数退避）
  int _sessionFixCount;
  NSString *_voice;
  NSString *_modelsDir;
  dispatch_queue_t _rvcQueue;
  dispatch_queue_t _engineQueue;
  dispatch_queue_t _pcmQueue;      // PCM 回传专用队列：绝不走主线程，UI 一卡音频就积压
  float *_pend;
  int _pendN;
  int _pendCap;
  BOOL _busy;
  int _rvcDropped;
  int _rvcFlush;                   // 短句补尾次数
  CFTimeInterval _lastInTime;      // 最后一次收到麦克风数据的时刻
  double _rvcMsTotal;   // 累计推理耗时，用于算 RTF
  int _rvcBlocks;
  // ---- 诊断：v2.3 起每 3 秒打一行，明天真机直接看 voice.log 定位 ----
  double _wsolaMsTotal;
  int _wsolaBlocks;
  double _wsolaMaxMs;

  // ---- v20 inline 模式：不建 AVAudioEngine，直接在 Zego 采集回调里换数据 ----
  BOOL _inline;          // YES = 变声挂在 Zego 采集回调上，本机不开第二套音频 IO
  float *_zRing;         // 变声结果的环形缓冲（48k 单声道 float）
  int _zCap;             // 环容量（样本）
  int _zRead;
  int _zCount;
  int _zDelay;           // 目标延迟样本数：靠它把"生产慢一拍"吃掉，保证不断音
  int _zUnderrun;        // 欠载插入的静音样本数
  float *_zIn;           // 回调里的输入临时缓冲（float）
  int16_t *_zOut;        // 回调里的输出临时缓冲
  float *_zIn48;         // 对齐到 48k 后的输入（回调采样率不是 48k 时用）
  int16_t *_zOut48;      // 处理完的 48k 结果，再折算回回调采样率
  double _zResPhase;     // 非整数倍换算的相位
  double _zOutGain;      // 变声输出电平归一目标增益（块级）
  double _zOutGainSm;    // 逐样本平滑后的实际增益（防止增益台阶变成"电流声"）
  // v32：输入能量门控。真机日志（B 端 iPhone XR / v21）证明：采集电平 -58 dBFS
  // （几乎静音）时 LLVC 输出仍有 -43 dBFS，再叠上 3.5 倍归一增益，推给 Zego 的
  // 能量被记成"上行声浪 43.7" —— 对方听到的就是变声器自己在喘气/沙沙电流。
  double _zInRmsSm;      // 输入原始 RMS（乘输入增益之前）的平滑值
  double _zGateSm;       // 逐样本平滑后的门值 0~1
  double _zLastGateLog;  // 上次打门控日志的时刻（秒）
  float _zPrevTail;      // 上一次输出的最后一个样本，用于 underrun 淡出/淡入
  BOOL _zWasUnderrun;    // 上一块是不是断流（用来做淡入）
  int _zUnderrunEvents;  // 断流次数（不是样本数），用来自适应加延迟
  int _zUnderrunSeen;    // 上一次已处理到的断流次数（原来是 static，会跨通话串味）
  int _zDelayBase;       // 本路由下的目标延迟（自适应加长前的基准），降回来用
  double _zLastUnderrunAt; // 最近一次真断流的时刻（秒），5 秒无断流就回落
  NSRecursiveLock *_engLock; // 只锁"引擎生命周期"，推理期间不堵 Zego 采集回调
  BOOL _zRouteObserverOn;
  int _zCallbacks;       // 回调次数，用于首帧/异常日志
  int _zLastSampleRate;  // 上次回调的采样率，变了就报一次
  int _zLastChannel;     // 上次回调的声道数
  BOOL _zLoggedFirstOut;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  FlutterMethodChannel *channel =
      [FlutterMethodChannel methodChannelWithName:@"rb_voice"
                                  binaryMessenger:[registrar messenger]];
  RbVoicePlugin *instance = [[RbVoicePlugin alloc] init];
  instance->_channel = channel;
  instance->_pitch = 8.0;
  instance->_voice = @"";
  instance->_nsOn = 1;      // 默认开降噪
  instance->_nsLevel = 1;
  instance->_engLock = [[NSRecursiveLock alloc] init];
  instance->_rvcQueue = dispatch_queue_create("rb_voice.rvc", DISPATCH_QUEUE_SERIAL);
  instance->_engineQueue = dispatch_queue_create("rb_voice.engine", DISPATCH_QUEUE_SERIAL);
  instance->_pcmQueue = dispatch_queue_create("rb_voice.pcm", DISPATCH_QUEUE_SERIAL);
  NSSetUncaughtExceptionHandler(&rb_uncaught_handler);
  // 路由监听：蓝牙/有线耳机插拔会换时钟域和采样率，必须知道，
  // 否则旧缓冲的数据和新路的数据拼在一起，接缝处必爆音。
  [[NSNotificationCenter defaultCenter] addObserver:instance
                                           selector:@selector(rb_onRouteChange:)
                                               name:AVAudioSessionRouteChangeNotification
                                             object:nil];
  instance->_zRouteObserverOn = YES;
  rb_flog(@"=== 插件注册 pid=%d ===", (int)getpid());
  rb_log_footprint(@"启动");
  [registrar addMethodCallDelegate:instance channel:channel];
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"log"]) {
    rb_flog(@"[Dart] %@", [call.arguments description]);
    result(nil);
  } else if ([call.method isEqualToString:@"logSession"]) {
    AVAudioSession *ses = [AVAudioSession sharedInstance];
    AVAudioSessionRouteDescription *rd = [ses currentRoute];
    NSMutableString *outs = [NSMutableString string];
    for (AVAudioSessionPortDescription *p in rd.outputs) {
      [outs appendFormat:@"%@(%@) ", p.portType, p.portName];
    }
    rb_flog(@"%@ 音频会话 category=%@ mode=%@ 采样率=%.0f 输出音量=%.2f 路由=[%@]",
            [call.arguments description] ?: @"",
            ses.category, ses.mode, ses.sampleRate, ses.outputVolume, outs);
    result(nil);
  } else if ([call.method isEqualToString:@"logFootprint"]) {
    rb_log_footprint([call.arguments description] ?: @"手动");
    result(nil);
  } else if ([call.method isEqualToString:@"enable"]) {
    rb_flog(@"enable 调用 参数=%@", call.arguments);
    NSNumber *pitch = nil;
    NSString *voice = nil;
    NSNumber *wantInline = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      pitch = ((NSDictionary *)call.arguments)[@"pitch"];
      voice = ((NSDictionary *)call.arguments)[@"voice"];
      wantInline = ((NSDictionary *)call.arguments)[@"inline"];
    }
    _pitch = pitch ? pitch.doubleValue : 8.0;
    if ([voice isKindOfClass:[NSString class]]) _voice = [voice copy];
    if (!rb_rvc_platform_supported()) {
      rb_flog(@"enable：本机不支持端侧变声，不启采集引擎，直接返回 0（Dart 侧走 Zego 自带麦）");
      result(@(0));
      return;
    }
    BOOL inlineMode = wantInline ? wantInline.boolValue : NO;
    // 起引擎绝不能占着主线程：VPIO 的 setVoiceProcessingEnabled 内部会走
    // AVFCapture 的全局设备注册锁，和 Zego 的音频/设备枚举撞上会主线程死锁，
    // 表现就是接听瞬间被系统 watchdog 杀掉（闪退）
    dispatch_async(_engineQueue, ^{
      BOOL ok = inlineMode ? [self startInlineEngine] : [self startEngine];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@(ok ? self->_sampleRate : 0));
      });
    });
  } else if ([call.method isEqualToString:@"setPitch"]) {
    NSNumber *pitch = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      pitch = ((NSDictionary *)call.arguments)[@"pitch"];
    }
    _pitch = pitch ? pitch.doubleValue : 8.0;
    dispatch_async(_engineQueue, ^{
      if (self->_shifter) {
        rb_wsola_set_pitch(self->_shifter, (float)self->_pitch);
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        result(nil);
      });
    });
  } else if ([call.method isEqualToString:@"setVoice"]) {
    NSString *voice = @"";
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      voice = ((NSDictionary *)call.arguments)[@"voice"];
    }
    if (![voice isKindOfClass:[NSString class]]) voice = @"";
    // 通话中（inline 已经挂着）不允许切音色：switchVoice 要在 @synchronized(self) 里
    // 装载 300ms 的 ONNX 会话，而 Zego 的采集回调也抢这把锁 —— 那 300ms 采集会整个卡住。
    if (_inline && _running) {
      rb_flog(@"通话中不允许切音色（会卡住音频线程），挂断后再切：%@", voice);
      dispatch_async(dispatch_get_main_queue(), ^{ result(@(0)); });
      return;
    }
    // 切音色要编译/装载模型，放后台队列，别卡主线程
    dispatch_async(_rvcQueue, ^{
      [self switchVoice:voice];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@((self->_rvcReady || self->_llvcReady) ? 1 : 0));
      });
    });
  } else if ([call.method isEqualToString:@"rvcAvailable"]) {
    result(@(rb_rvc_platform_supported() ? 1 : 0));
  } else if ([call.method isEqualToString:@"voiceReady"]) {
    // 当前音色的端侧模型是否已装载成功（1=真的在跑 RVC/LLVC，0=回退 WSOLA/原声）
    result(@((_rvcReady || _llvcReady) ? 1 : 0));
  } else if ([call.method isEqualToString:@"preload"]) {
    // 进页面/选音色时就把模型编译好，接听那一刻直接开采集出声，不再现编译
    NSString *voice = @"";
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      voice = ((NSDictionary *)call.arguments)[@"voice"];
    }
    if (![voice isKindOfClass:[NSString class]]) voice = @"";
    dispatch_async(_rvcQueue, ^{
      [self switchVoice:voice];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@((self->_rvcReady || self->_llvcReady) ? 1 : 0));
      });
    });
  } else if ([call.method isEqualToString:@"setDenoise"]) {
    NSNumber *on = nil;
    NSNumber *level = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      on = ((NSDictionary *)call.arguments)[@"on"];
      level = ((NSDictionary *)call.arguments)[@"level"];
    }
    if (on) _nsOn = on.intValue > 0 ? 1 : 0;
    if (level) {
      int lv = level.intValue;
      if (lv < 0) lv = 0;
      if (lv > 2) lv = 2;
      _nsLevel = lv;
    }
    dispatch_async(_engineQueue, ^{
      if (self->_ns) {
        rb_ns_set_enabled(self->_ns, self->_nsOn);
        rb_ns_set_level(self->_ns, self->_nsLevel);
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        result(nil);
      });
    });
  } else if ([call.method isEqualToString:@"setSpeaker"]) {
    // v40：免提按钮。Zego 的 setAudioRouteToSpeaker 在本 App 的原生会话
    // （PlayAndRecord/VoiceChat + 自己的 override）里会被覆盖，这里直接对
    // 共享 AVAudioSession 做 PortOverride，开=扬声器，关=回到听筒。
    BOOL on = NO;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      id v = ((NSDictionary *)call.arguments)[@"on"];
      if ([v isKindOfClass:[NSNumber class]]) on = [v boolValue];
    }
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *spErr = nil;
    AVAudioSessionPortOverride ov = on ? AVAudioSessionPortOverrideSpeaker
                                       : AVAudioSessionPortOverrideNone;
    [session overrideOutputAudioPort:ov error:&spErr];
    rb_flog(@"免提=%@ 路由=%@ %@", on ? @"开(扬声器)" : @"关(听筒)",
            [self routeDescription], spErr ? spErr.localizedDescription : @"");
    result(@(spErr == nil));
  } else if ([call.method isEqualToString:@"setGain"]) {
    // 真机上调音量用：不用重编，Dart 侧 RbVoice.setGain 直接生效。
    // 合法区间跟 C 侧一致（0.1~4.0），超界忽略。
    NSNumber *g = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      g = ((NSDictionary *)call.arguments)[@"gain"];
    }
    if (g && g.floatValue > 0.1f && g.floatValue < 4.0f) {
      _llvcGain = g.floatValue;
      rb_llvc *ctx = _llvc;
      if (ctx) rb_llvc_set_gain(ctx, _llvcGain);
      rb_flog(@"LLVC 增益设为 %.2f", _llvcGain);
    }
    result(nil);
  } else if ([call.method isEqualToString:@"playProbe"]) {
    [self playProbe];
    result(nil);
  } else if ([call.method isEqualToString:@"reassertSession"]) {
    // 本机不跑自己的采集（iOS 12）时，会话完全归 Zego 管，这里不能插手：
    // 一 setActive 就把 Zego 的输出单元拆了。
    if (!rb_rvc_platform_supported()) {
      rb_flog(@"reassertSession 跳过：本机不是端侧变声平台，会话归 Zego 管");
      result(nil);
      return;
    }
    // 停铃声/第三方播放器刚把会话关掉时立刻抢回来，比等看门狗快一秒
    dispatch_async(_engineQueue, ^{
      [self applySessionCategory:YES];
      if (self->_engine && !self->_engine.isRunning) {
        NSError *e = nil;
        [self->_engine startAndReturnError:&e];
        if (self->_sidetoneOn && self->_selfPlayer) {
          @try { [self->_selfPlayer play]; } @catch (NSException *e) {}
        }
      }
      rb_flog(@"reassertSession：category=%@ 路由=%@ 采样率=%.0f",
              [AVAudioSession sharedInstance].category, [self routeDescription],
              [AVAudioSession sharedInstance].sampleRate);
      dispatch_async(dispatch_get_main_queue(), ^{ result(nil); });
    });
  } else if ([call.method isEqualToString:@"setSidetone"]) {
    NSNumber *on = nil;
    NSNumber *vol = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      on = ((NSDictionary *)call.arguments)[@"on"];
      vol = ((NSDictionary *)call.arguments)[@"volume"];
    }
    if (on) _sidetoneOn = on.boolValue;
    if ([vol isKindOfClass:[NSNumber class]]) {
      float v = vol.floatValue;
      if (v < 0) v = 0;
      if (v > 1.5f) v = 1.5f;
      _sidetoneVolume = v;
    }
    __weak RbVoicePlugin *weakSelf = self;
    dispatch_async(_engineQueue, ^{
      RbVoicePlugin *st = weakSelf;
      if (!st) { dispatch_async(dispatch_get_main_queue(), ^{ result(nil); }); return; }
      if (st->_sidetoneOn) {
        if (st->_engine && st->_running) {
          @synchronized(st) {
          if (!st->_selfPlayer && st->_playFmt) {
            st->_selfPlayer = [[AVAudioPlayerNode alloc] init];
            @try {
              [st->_engine attachNode:st->_selfPlayer];
              [st->_engine connect:st->_selfPlayer
                                to:st->_engine.mainMixerNode
                            format:st->_playFmt];
            } @catch (NSException *e) {
              rb_flog(@"耳返挂载失败：%@", e.reason);
              st->_selfPlayer = nil;
            }
          }
          if (st->_selfPlayer) {
            st->_selfPlayer.volume = st->_sidetoneVolume;
            @try {
              if (!st->_selfPlayer.isPlaying) [st->_selfPlayer play];
            } @catch (NSException *e) {
              rb_flog(@"耳返启动失败：%@", e.reason);
            }
          }
          }
        }
      } else if (st->_selfPlayer) {
        @synchronized(st) {
        // 关耳返就把 player 从引擎上摘掉，让引擎退回「只采集」，
        // 把设备的输出通道完整还给 Zego。
        @try { [st->_selfPlayer stop]; } @catch (NSException *e) {}
        @try { [st->_engine disconnectNodeOutput:st->_selfPlayer]; } @catch (NSException *e) {}
        @try { [st->_engine detachNode:st->_selfPlayer]; } @catch (NSException *e) {}
        st->_selfPlayer = nil;
        }
      }
      rb_flog(@"耳返 %@ 音量=%.2f 输出=%d（开着外放容易啸叫，戴耳机最稳）",
              st->_sidetoneOn ? @"开" : @"关", st->_sidetoneVolume,
              st->_selfPlayer ? 1 : 0);
      dispatch_async(dispatch_get_main_queue(), ^{ result(nil); });
    });
  } else if ([call.method isEqualToString:@"prewarm"]) {
    // 进通话页先把麦克风引擎（含 VPIO）起好。
    // VPIO 初始化会走 AVFCapture 的全局设备锁，和 Zego 首次枚举设备撞上就是死锁；
    // 提前几秒起好，接听时只做轻量校正，彻底避开这条锁路径。
    // 预热时就要把当前预设的音调带进来：shifter 是按 _pitch 建的，
    // 这里不设就只能用默认 8.0，用户选了别的预设也听不出变化。
    NSNumber *prePitch = nil;
    NSNumber *preVpio = nil;
    NSNumber *preInline = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      prePitch = ((NSDictionary *)call.arguments)[@"pitch"];
      preVpio = ((NSDictionary *)call.arguments)[@"vpio"];
      preInline = ((NSDictionary *)call.arguments)[@"inline"];
    }
    if ([prePitch isKindOfClass:[NSNumber class]]) _pitch = prePitch.doubleValue;
    if ([preVpio isKindOfClass:[NSNumber class]]) _vpioWanted = preVpio.boolValue;
    if (!rb_rvc_platform_supported()) {
      // 低版本（iOS 12）不再起我们自己的采集引擎。
      // 真机证据：A 端起引擎后，(1) 4800 帧踩爆 WSOLA 缓冲直接 SIGSEGV；
      // (2) 引擎是全双工，占住输出通道，Zego 的远端播放出不来，右侧声浪恒 0.0；
      // (3) checkSession 抢会话时把 AVFAudio 抛出 _engine->IsRunning()，SIGABRT。
      // 这个机型本来就不需要变声，交回 Zego 自带麦克风最稳。
      rb_flog(@"prewarm：本机系统 %@ 不支持端侧变声，本机不启采集引擎（走 Zego 自带麦克风，麦克风权限=%d，2=已允许）",
              [UIDevice currentDevice].systemVersion, rb_perm_int());
      dispatch_async(dispatch_get_main_queue(), ^{ result(@(0)); });
      return;
    }
    rb_flog(@"prewarm 音调=%.1f 半音 vpio=%d", _pitch, (int)_vpioWanted);
    if (preInline.boolValue) {
      // v20：inline 模式预热只装模型，绝不建 AVAudioEngine。
      // 一旦建了，本机就有第二套音频 IO，Zego 那边立刻收不到对方（v19 已实测）。
      _inline = YES;
      rb_flog(@"prewarm：inline 模式，只预装模型，不启 AVAudioEngine");
      dispatch_async(_rvcQueue, ^{
        [self switchVoice:self->_voice];
        int ready = (self->_llvcReady || self->_rvcReady) ? 1 : 0;
        rb_flog(@"prewarm：inline 模型就绪=%d 音色=%@", ready,
                self->_voice.length ? self->_voice : @"-");
        dispatch_async(dispatch_get_main_queue(), ^{ result(@(48000)); });
      });
      return;
    }
    dispatch_async(_engineQueue, ^{
      BOOL ok = [self startEngine];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@(ok ? self->_sampleRate : 0));
      });
    });
  } else if ([call.method isEqualToString:@"audioInfo"]) {
    // 一次性把「能不能录、录出来是什么格式、走哪条路、输出多大」全抖出来。
    // 排查"对方听不到我"时，这几项能直接把人分成两类：没授权 / 授权了但采集坏了。
    AVAudioSession *as = [AVAudioSession sharedInstance];
    AVAudioFormat *inFmt = _engine ? [_engine.inputNode inputFormatForBus:0] : nil;
    result(@{
      @"perm" : @(rb_perm_int()),
      @"category" : as.category ?: @"",
      @"mode" : as.mode ?: @"",
      @"sessionRate" : @((int)as.sampleRate),
      @"route" : [self routeDescription] ?: @"",
      @"volume" : @(as.outputVolume),
      @"engineRunning" : @(_running && _engine.isRunning),
      @"engineRate" : @(inFmt ? (int)inFmt.sampleRate : 0),
      @"voiceReady" : @((_rvcReady || _llvcReady) ? 1 : 0),
      @"sidetone" : @(_sidetoneOn ? 1 : 0),
    });
  } else if ([call.method isEqualToString:@"stop"]) {
    dispatch_async(_engineQueue, ^{
      [self stopEngine];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(nil);
      });
    });
  } else {
    result(FlutterMethodNotImplemented);
  }
}

// ---------------- 模型目录与音色切换 ----------------

/// 每个音色槽位的目标基频（Hz）。
/// LLVC 是掩码式 VC，输出 F0 等于输入 F0（实测教师给 115/145/176Hz 都拉不动），
/// 所以年龄/性别的音高层级只能靠 rb_llvc_set_target_hz 这一级移调来给：
/// 模型负责音色，基频在这里定，七个槽位才真的听得出来是七个人。
/// 0 = 不移调（真声级就是官方模型的原始输出）。
/// v45 批量音色 id 形如 ll_x_m098 / ll_x_of300：
/// 前缀 m/f/om/of 决定复用哪个模型，末尾三位数字就是目标基频。
/// 把 id 解析成 (模型别名, 目标基频)，解析不出来返回 NO。
static BOOL rb_voice_parse_v45(NSString *voice, NSString **alias, float *hz) {
  if (![voice hasPrefix:@"ll_x_"]) return NO;
  NSString *body = [voice substringFromIndex:5];   // 例如 m098 / of300
  if (body.length < 4) return NO;
  NSString *letters = [body substringToIndex:body.length - 3];
  NSString *digits = [body substringFromIndex:body.length - 3];
  for (NSInteger i = 0; i < (NSInteger)digits.length; i++) {
    unichar ch = [digits characterAtIndex:i];
    if (ch < '0' || ch > '9') return NO;
  }
  float v = (float)[digits integerValue];
  if (v < 65.0f || v > 400.0f) return NO;
  NSString *a = nil;
  if ([letters isEqualToString:@"om"]) a = @"old_male";
  else if ([letters isEqualToString:@"of"]) a = @"old_female";
  else if ([letters isEqualToString:@"m"]) a = @"mid_male";
  else if ([letters isEqualToString:@"f"]) a = @"mid_female";
  if (!a) return NO;
  if (alias) *alias = a;
  if (hz) *hz = v;
  return YES;
}

static float rb_voice_target_hz(NSString *voice) {
  if (![voice isKindOfClass:[NSString class]] || voice.length == 0) return 0.0f;
  if ([voice isEqualToString:@"ll_youth_male"])   return 175.0f;
  if ([voice isEqualToString:@"ll_mid_male"])     return 145.0f;
  if ([voice isEqualToString:@"ll_old_male"])     return 118.0f;
  if ([voice isEqualToString:@"ll_youth_female"]) return 265.0f;
  if ([voice isEqualToString:@"ll_mid_female"])   return 215.0f;
  if ([voice isEqualToString:@"ll_old_female"])   return 180.0f;
  {
    float hz = 0.0f;
    if (rb_voice_parse_v45(voice, NULL, &hz)) return hz;
  }
  // 真声级、以及任何自定义热加载模型：保持原样，不叠加移调
  return 0.0f;
}

- (NSString *)modelsDir {
  if (_modelsDir) return _modelsDir;
  NSArray<NSString *> *paths =
      NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
  NSString *docs = paths.firstObject ?: NSTemporaryDirectory();
  _modelsDir = [docs stringByAppendingPathComponent:@"rvc"];
  [[NSFileManager defaultManager] createDirectoryAtPath:_modelsDir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  return _modelsDir;
}

- (void)switchVoice:(NSString *)voice {
  NSString *v = voice ?: @"";
  @synchronized(self) {
    // 同一个音色已经装载成功就直接复用，避免接听时又编译一遍 230MB 模型
    BOOL same = [_voice isEqualToString:v];
    if (v.length > 0 && same && ((_rvcReady && _rvc) || (_llvcReady && _llvc))) return;
    // 先摘掉指针再销毁，音频线程/推理线程不会再摸到已释放的上下文
    rb_rvc *oldRvc = _rvc;
    rb_llvc *oldLlvc = _llvc;
    // 置空 + 销毁必须在引擎锁里：推理线程此刻可能正拿着这俩指针跑一块
    [_engLock lock];
    _rvc = NULL;
    _llvc = NULL;
    _rvcReady = NO;
    _llvcReady = NO;
    _llvcPrimed = NO;
    if (oldRvc) rb_rvc_destroy(oldRvc);
    if (oldLlvc) rb_llvc_destroy(oldLlvc);
    [_engLock unlock];
    _voice = [v copy];
    if (_voice.length == 0) return;
    _rvcDropped = 0;
    _rvcMsTotal = 0;
    _rvcBlocks = 0;

    // 音色 id 以 ll_ 开头 = 走 LLVC（神经声码器转换，26ms 一块）；
    // 其余仍走端侧 RVC（需要凑满 2.32 秒一片）。
    if ([_voice hasPrefix:@"ll_"]) {
      if (!rb_llvc_platform_supported()) {
        rb_flog(@"本机系统 %@ 不支持 LLVC（需要 iOS 18+），这一通回退 WSOLA 变调",
                [UIDevice currentDevice].systemVersion);
        return;
      }
      if (_sampleRate > 0 && _sampleRate != 48000) {
        rb_flog(@"采集采样率 %d 不是 48000，LLVC 会走音，这一通回退 WSOLA", _sampleRate);
        return;
      }
      NSString *path = [self llvcModelPathForVoice:_voice];
      if (path.length == 0) {
        rb_flog(@"LLVC 音色 %@ 找不到模型文件，回退 WSOLA", _voice);
        return;
      }
      rb_flog(@"开始装载 LLVC 音色 %@ ← %@", _voice, path.lastPathComponent);
      _llvc = rb_llvc_create(path.UTF8String);
      _llvcReady = (_llvc && rb_llvc_is_ready(_llvc)) ? YES : NO;
      _llvcPrimed = NO;
      _llvcLoggedBlocks = 0;
      // 通话中调过的增益要能续上，否则换一次音色就被模型默认值盖回去
      if (_llvc && _llvcGain > 0.1f) rb_llvc_set_gain(_llvc, _llvcGain);
      // 音高层级由槽位决定：模型只换音色，F0 在这一级被拉到目标值
      if (_llvc) {
        float hz = rb_voice_target_hz(voice);
        rb_llvc_set_target_hz(_llvc, hz);
        rb_flog(@"LLVC 音色 %@ 目标基频 %.0fHz", voice, hz);
      }
      rb_log_footprint([NSString stringWithFormat:@"装载LLVC %@ 后", v]);
      rb_flog(@"LLVC 音色 %@ 装载结果=%d", _voice, (int)_llvcReady);
      return;
    }

    if (!rb_rvc_platform_supported()) {
      rb_flog(@"模型未就绪或系统不支持，回退 WSOLA");
      return;
    }
    rb_flog(@"开始装载音色 %@", _voice);
    _rvc = rb_rvc_create([[self modelsDir] UTF8String], [_voice UTF8String]);
    _rvcReady = (_rvc && rb_rvc_is_ready(_rvc)) ? YES : NO;
    rb_log_footprint([NSString stringWithFormat:@"装载%@后", v]);
    rb_flog(@"音色 %@ 装载结果=%d", _voice, (int)_rvcReady);
    // 内存闸门：RVC 的 hub(378MB)+gen(116MB) 在 3GB 机型上装完 footprint 会顶到
    // 1.3~1.6GB，而进程上限约 1.4GB，接听时 Zego 再要几百 MB 就直接被 jetsam 杀。
    // 宁可退化成 WSOLA（只是不像真人），也不能让整通电话把 App 带走。
    if (_rvcReady) {
      double mb = rb_footprint_mb();
      if (mb > RB_MEM_GUARD_MB) {
        rb_flog(@"内存闸门触发：%@ 装载后 footprint=%.0fMB > %.0fMB，卸载回退 WSOLA",
                v, mb, (double)RB_MEM_GUARD_MB);
        rb_rvc *big = _rvc;
        [_engLock lock];
        _rvc = NULL;
        _rvcReady = NO;
        if (big) rb_rvc_destroy(big);
        [_engLock unlock];
        return;
      }
    }
  }
}

/// LLVC 模型路径解析。优先级：
///   1. 沙盒 Documents/rvc/<voice>.onnx         （用 AFC/文件 App 自己塞的，方便换音色不重装）
///   2. 沙盒 Documents/rvc/llvc_<short>_24k.onnx（有就优先）→ 再看 _16k.onnx
///   3. 包内 flutter_assets/assets/llvc/llvc_<short>_24k.onnx → 再看 _16k.onnx
/// 音色 id 形如 ll_f8312，short 即 f8312。
///
/// 坑：Flutter 3.x 之后 flutter_assets 不再放 Runner.app 根目录，而是塞进
/// Runner.app/Frameworks/App.framework/flutter_assets，mainBundle 上
/// pathForResource:inDirectory:@"flutter_assets/…" 永远返回 nil（真机日志
/// "LLVC 音色 ll_f8312 找不到模型文件，回退 WSOLA" 就是这个）。所以这里把
/// 旧布局、新布局、App.framework 的 bundle 三种都试一遍，最后再全包递归兜底。
/// LLVC 模型路径解析。优先级：
///   1. 沙盒 Documents/rvc/<voice>.onnx         （用 AFC/文件 App 自己塞的，方便换音色不重装）
///   2. 沙盒 Documents/rvc/llvc_<short>_24k.onnx（有就优先）→ 再看 _16k.onnx
///   3. 包内 flutter_assets/assets/llvc/llvc_<short>_24k.onnx → 再看 _16k.onnx
/// 音色 id 形如 ll_f8312，short 即 f8312。
///
/// 坑：Flutter 3.x 之后 flutter_assets 不再放 Runner.app 根目录，而是塞进
/// Runner.app/Frameworks/App.framework/flutter_assets，mainBundle 上
/// pathForResource:inDirectory:@"flutter_assets/…" 永远返回 nil（真机日志
/// "LLVC 音色 ll_f8312 找不到模型文件，回退 WSOLA" 就是这个）。所以这里把
/// 旧布局、新布局、App.framework 的 bundle 三种都试一遍，最后再全包递归兜底。

- (NSString *)llvcModelPathForVoice:(NSString *)voice {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *dir = [self modelsDir];
  NSString *a = [dir stringByAppendingPathComponent:[voice stringByAppendingString:@".onnx"]];
  if ([fm fileExistsAtPath:a]) return a;
  NSString *shortId = [voice hasPrefix:@"ll_"] ? [voice substringFromIndex:3] : voice;
  // v45 批量音色只复用现有模型：ll_x_m098 → mid_male，ll_x_of300 → old_female
  {
    NSString *alias = nil;
    if (rb_voice_parse_v45(voice, &alias, NULL)) shortId = alias;
  }
  // 24k 优先：原生侧按文件名里的 "_24k" 自动切到 chunk 624 / front 48 / 2 倍重采样，
  // 所以这里只负责"有 24k 就用 24k，没有才回退 16k"，不用另开接口。
  NSArray<NSString *> *files = @[
    [NSString stringWithFormat:@"llvc_%@_24k.onnx", shortId],
    [NSString stringWithFormat:@"llvc_%@_16k.onnx", shortId]
  ];

  NSString *main = [NSBundle mainBundle].bundlePath;
  NSMutableArray<NSString *> *roots = [NSMutableArray array];
  // 新布局（Flutter 3.x 实际用的这个）
  [roots addObject:[main stringByAppendingPathComponent:@"Frameworks/App.framework/flutter_assets/assets/llvc"]];
  // 旧布局
  [roots addObject:[main stringByAppendingPathComponent:@"flutter_assets/assets/llvc"]];
  // 直接问 FlutterViewController 所在的 bundle，版本再变也能跟上
  Class fvc = NSClassFromString(@"FlutterViewController");
  if (fvc) {
    NSString *fw = [NSBundle bundleForClass:fvc].bundlePath;
    if (fw.length) [roots addObject:[fw stringByAppendingPathComponent:@"flutter_assets/assets/llvc"]];
  }

  for (NSString *file in files) {
    NSString *b = [dir stringByAppendingPathComponent:file];
    if ([fm fileExistsAtPath:b]) return b;

    for (NSString *r in roots) {
      NSString *c = [r stringByAppendingPathComponent:file];
      if ([fm fileExistsAtPath:c]) {
        rb_flog(@"LLVC 模型命中 %@", c);
        return c;
      }
    }

    // 兜底：包内递归找同名文件（只在前面全落空时跑一次，代价可接受）
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:main];
    NSInteger guard = 0;
    for (NSString *rel in en) {
      if (++guard > 20000) break;
      if ([[rel lastPathComponent] isEqualToString:file]) {
        NSString *full = [main stringByAppendingPathComponent:rel];
        rb_flog(@"LLVC 模型递归命中 %@", full);
        return full;
      }
    }
  }
  rb_flog(@"LLVC 模型四种路径全落空：%@（沙盒/新布局/旧布局/递归）", [files componentsJoinedByString:@","]);
  return nil;
}

// ---------------- 引擎启停 ----------------

/// 只改音频会话，不创建/重建引擎。可反复调用，代价很低。
- (void)applySessionCategory:(BOOL)activate {
  NSError *err = nil;
  AVAudioSession *session = [AVAudioSession sharedInstance];
  // v21：默认走听筒，不再要 DefaultToSpeaker。
  // 上一版双端都外放，各自的喇叭声音又被自己的麦克风收回去：
  // A 听到的是"自己的原声 + 自己变调后的回声"，叠在一起就是"变声极差"。
  // 听筒模式 + VoiceChat 模式本身带硬件 AEC，才是通话该有的形态。
  // 想外放的用户在通话界面点扬声器按钮即可（Zego setAudioRouteToSpeaker）。
  [session setCategory:AVAudioSessionCategoryPlayAndRecord
                   mode:AVAudioSessionModeVoiceChat
                options:AVAudioSessionCategoryOptionAllowBluetooth
                  error:&err];
  // 通话中这条路径必须「幂等且零副作用」：只改 category，别的一概不碰。
  // setPreferredSampleRate / setPreferredIOBufferDuration / overrideOutputAudioPort
  // 都会触发 IO 重配或路由切换，通话中调用一样会打断 Zego 的播放单元。
  if (!activate) {
    return;
  }
  [session setPreferredSampleRate:48000.0 error:nil];
  [session setPreferredIOBufferDuration:0.01 error:nil];
  [session setActive:YES error:&err];
  // 显式声明"不强制外放"：否则上一次通话切过的 Speaker 状态会被继承下来
  NSError *ovErr = nil;
  [session overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:&ovErr];
  if (err) {
    rb_flog(@"音频会话设置告警: %@", err.localizedDescription);
  } else {
    rb_flog(@"音频会话已激活 category=PlayAndRecord mode=VoiceChat");
  }
}

/// 路由变化（插拔耳机、连上蓝牙、拔掉线）：换设备等于换时钟域，
/// 旧缓冲里的数据已经不能用了，必须丢掉并对齐。
- (void)rb_onRouteChange:(NSNotification *)note {
  NSInteger reason = 0;
  id r = note.userInfo[AVAudioSessionRouteChangeReasonKey];
  if (r) reason = [r integerValue];
  NSString *route = [self routeDescription];
  AVAudioSession *ses = [AVAudioSession sharedInstance];
  BOOL bt = [route containsString:@"Bluetooth"];
  BOOL wired = [route containsString:@"Headset"] || [route containsString:@"Headphone"] ||
               [route containsString:@"LineOut"];
  rb_flog(@"路由变化 reason=%ld 新路由=[%@] 会话率=%.0f 蓝牙=%d 有线耳机=%d 引擎=%d",
          (long)reason, route, ses.sampleRate, (int)bt, (int)wired, (int)_running);
  // 只对"真的换了设备/换了 category"做清空。RouteConfigurationChange 这类
  // 高频通知如果也清，通话会出现周期性掉音。
  BOOL realChange = (reason == AVAudioSessionRouteChangeReasonNewDeviceAvailable ||
                     reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable ||
                     reason == AVAudioSessionRouteChangeReasonCategoryChange);
  @synchronized(self) {
    if (_zRing && realChange) {
      _zRead = 0;
      _zCount = 0;
      _zPrevTail = 0.0f;
      _zWasUnderrun = YES;
      if (_llvc) {
        [_engLock lock];
        rb_llvc_reset_ring(_llvc);
        [_engLock unlock];
      }
    }
    // v33：蓝牙不再强拉 90ms。这里原来写死"至少要 90ms"，但没有任何真机数据支撑，
    // 而它跟 applyInlineDelayForRate 里的 4320 是两处独立的硬编码 —— 一处改了一处
    // 没改，就会出现"蓝牙进来先被抬到 90ms，再被路由重设回 90ms"的僵局。
    // 现在统一由基准 60ms 起步，真抖就由断流自适应 +20ms 一档往上加。
    if (bt && _zDelay < 2880) {
      _zDelay = 2880;
    }
  }
  if (bt) {
    rb_flog(@"蓝牙通话耳机已接管：变声链路本身是 16k 模型，变声带宽不受影响；"
             "A 的声音会被降到 16k（像电话），端到端多 100~150ms，属正常");
  }
}

/// 会话采样率不是 48000 就重启一次会话换回来。
/// 采集链路（尤其 LLVC 的 48k↔16k 重采样）是按 48k 写死的，跑在 44.1k 上
/// 音色会整体降 1.4 个半音，20ms 一帧也会变成 21.8ms。
/// 只在起引擎前调用（Zego 还没推流），不会打断正在进行的通话。
- (void)force48kIfNeeded {
  AVAudioSession *session = [AVAudioSession sharedInstance];
  double sr = session.sampleRate;
  if (sr > 47000.0 && sr < 49000.0) return;
  NSError *err = nil;
  rb_flog(@"会话采样率 %.0f 不是 48000，重启会话换回 48k", sr);
  [session setActive:NO
         withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
               error:&err];
  [session setPreferredSampleRate:48000.0 error:nil];
  [self applySessionCategory:YES];
  rb_flog(@"换频后会话采样率 %.0f", session.sampleRate);
}

- (NSString *)routeDescription {
  AVAudioSessionRouteDescription *rd = [AVAudioSession sharedInstance].currentRoute;
  NSMutableArray *outs = [NSMutableArray array];
  for (AVAudioSessionPortDescription *p in rd.outputs) {
    [outs addObject:[NSString stringWithFormat:@"%@(%@)", p.portType, p.portName]];
  }
  return [outs componentsJoinedByString:@","];
}

/// 会话看门狗。
/// 真机日志：接听时 audioplayers 停掉铃声后，它会把自己的音频会话关掉，
/// 整个 App 掉回默认的 SoloAmbient/扬声器/音量0.4——Zego 的播放和我们的
/// 耳返同时变成哑巴（拉流 Playing、首帧到了，就是没声）。
/// 所以每秒 Check 一次：category 只要不是 PlayAndRecord 就抢回来。
- (void)startSessionWatch {
  if (_sessionWatch) return;
  _sessionWatch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _engineQueue);
  if (!_sessionWatch) return;
  dispatch_source_set_timer(_sessionWatch,
                            dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC),
                            1 * NSEC_PER_SEC,
                            200 * NSEC_PER_MSEC);
  __weak RbVoicePlugin *weakSelf = self;
  dispatch_source_set_event_handler(_sessionWatch, ^{
    [weakSelf checkSession];
  });
  dispatch_resume(_sessionWatch);
}

/// 只拆采集/播放引擎，保留已装载的 LLVC/RVC 模型（重建后 switchVoice 会直接复用）
- (void)teardownEngineKeepModel {
  if (_sessionWatch) {
    dispatch_source_cancel(_sessionWatch);
    _sessionWatch = nil;
  }
  if (_selfPlayer) {
    @try {
      [_selfPlayer stop];
    } @catch (NSException *e) {
    }
    _selfPlayer = nil;
  }
  _sidPending = 0;
  _playFmt = nil;
  if (_engine) {
    @try {
      [_engine.inputNode removeTapOnBus:0];
    } @catch (NSException *e) {
    }
    [_engine stop];
    _engine = nil;
  }
  if (_shifter) {
    rb_wsola_destroy(_shifter);
    _shifter = NULL;
  }
  if (_ns) {
    rb_ns_destroy(_ns);
    _ns = NULL;
  }
  // 这几块缓冲在 inline 模式下会被 Zego 音频线程里的回调直接读写，
  // 在这里 free 会和回调撞车（挂断瞬间偶发闪退的另一个来源），只复位容量。
  _cap = 0;
  _running = NO;
}

- (void)checkSession {
  if (!_running) return;
  AVAudioSession *session = [AVAudioSession sharedInstance];
  BOOL ok = [session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord];
  if (!ok) {
    // 幂等修复：只 setCategory，不 setActive、不碰 IO 参数、不碰引擎。
    // 这样就算铃声/别的 App 每两秒把会话打下去一次，我们也能一直纠正回来，
    // 而不会像 v15 的 setActive 抢回那样把 Zego 的输出单元反复拆掉重建。
    // 日志做 3 秒节流，避免刷屏。
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - _lastRepairAt >= 3.0) {
      _lastRepairAt = now;
      _sessionFixCount++;
      rb_flog(@"会话被外部改成 %@ mode=%@ 路由=%@ → 幂等改回 PlayAndRecord（第%d次，不动 IO）",
              session.category, session.mode, [self routeDescription], _sessionFixCount);
    }
    [self applySessionCategory:NO];
  } else if (_sessionFixCount > 0) {
    rb_flog(@"会话已恢复 PlayAndRecord（本轮纠正 %d 次）", _sessionFixCount);
    _sessionFixCount = 0;
  }
  // 引擎被停过：只尝试拉起，绝不重搭（重搭会重置 VPIO 和整条音频链路，
  // 通话中那一下等于把对方的声音再掐一遍 —— 真机 B 端 -10868 → 重搭的那一版
  // 右侧声浪整段 0.0）。
  if (_engine && !_engine.isRunning) {
    NSError *err = nil;
    _engineRestartFails++;
    @try {
      [_engine startAndReturnError:&err];
    } @catch (NSException *ex) {
      rb_flog(@"拉起引擎抛异常：%@", ex.reason);
      err = [NSError errorWithDomain:@"rb_voice" code:-1 userInfo:nil];
    }
    if (err) {
      rb_flog(@"引擎被停过（第%d次），拉起失败：%@（不重搭）", _engineRestartFails,
              err.localizedDescription);
    } else {
      rb_flog(@"引擎被停过（第%d次），已重新拉起", _engineRestartFails);
      _engineRestartFails = 0;
      if (_sidetoneOn && _selfPlayer) {
        @try { [_selfPlayer play]; } @catch (NSException *e) {}
      }
    }
  }
}

// ==================== v20：inline 模式（挂在 Zego 采集回调上） ====================
//
// 为什么不再自建 AVAudioEngine —— 三次真机数据指向同一件事：
//   v12  A 不起引擎          → A 的「右侧声浪」15.9/24.6，能收到对方；
//   v16  A、B 都起引擎        → 两边「右侧声浪」全程 0.0，全哑；
//   v19  B 接听 12 秒后起引擎 → B 的「右侧声浪」从 10.2 直接掉到 0.0 并再没回来。
// 结论：本机只要再开一套音频 IO，Zego 的播放管线就被拆掉。
//
// 现在的做法：Zego 自己采集（AEC/AGC/NS 照常），在它的
// onProcessCapturedAudioData 回调里把 PCM 换成变声后的数据，
// 整机只有 Zego 一套 IO，不存在抢。
//
// 回调在实时线程上，LLVC 一块要 22ms，不能在里面等，所以做一条延迟线：
// 回调只负责「塞进去 / 取出来」，推理在 _rvcQueue 上异步跑，_zDelay 抹平抖动。

// ---- 运行时拿 Zego 引擎（不 import 头文件、不链接符号）----
static id rb_zego_engine(void) {
  Class cls = NSClassFromString(@"ZegoExpressEngine");
  if (!cls) return nil;
  SEL sel = sel_registerName("sharedEngine");
  if (![cls respondsToSelector:sel]) return nil;
  return ((id (*)(id, SEL))objc_msgSend)(cls, sel);
}

static id rb_zego_process_config(int sampleRate, int channel) {
  Class cls = NSClassFromString(@"ZegoCustomAudioProcessConfig");
  if (!cls) return nil;
  id obj = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("new"));
  if (!obj) return nil;
  @try {
    [obj setValue:@(sampleRate) forKey:@"sampleRate"];
    [obj setValue:@(channel) forKey:@"channel"];
    [obj setValue:@(0) forKey:@"samples"];
  } @catch (NSException *e) {
    rb_flog(@"inline：配置对象字段写不进去（%@），按默认值继续", e.reason);
  }
  return obj;
}

/// 把 self 挂成 Zego 的采集处理回调，并打开「采集前处理」
- (BOOL)rb_attachZegoInlineHandler {
  id engine = rb_zego_engine();
  if (!engine) {
    rb_flog(@"inline：拿不到 ZegoExpressEngine，挂不上回调");
    return NO;
  }
  SEL setH = sel_registerName("setCustomAudioProcessHandler:");
  if ([engine respondsToSelector:setH]) {
    ((void (*)(id, SEL, id))objc_msgSend)(engine, setH, self);
  }
  SEL en = sel_registerName("enableCustomAudioCaptureProcessing:config:");
  if (![engine respondsToSelector:en]) {
    rb_flog(@"inline：Zego 不支持 enableCustomAudioCaptureProcessing，挂不上回调");
    return NO;
  }
  id cfg = rb_zego_process_config(48000, 1);
  if (!cfg) {
    rb_flog(@"inline：拿不到 ZegoCustomAudioProcessConfig，挂不上回调");
    return NO;
  }
  @try {
    ((void (*)(id, SEL, BOOL, id))objc_msgSend)(engine, en, YES, cfg);
  } @catch (NSException *e) {
    rb_flog(@"inline：开采集处理抛异常 %@", e.reason);
    return NO;
  }
  return YES;
}

- (void)rb_detachZegoInlineHandler {
  id engine = rb_zego_engine();
  if (!engine) return;
  SEL en = sel_registerName("enableCustomAudioCaptureProcessing:config:");
  id cfg = rb_zego_process_config(48000, 1);
  if (cfg && [engine respondsToSelector:en]) {
    @try {
      ((void (*)(id, SEL, BOOL, id))objc_msgSend)(engine, en, NO, cfg);
    } @catch (NSException *e) {
      rb_flog(@"inline：关采集处理抛异常 %@", e.reason);
    }
  }
}

/// 当前输出是不是蓝牙（HFP/A2DP 都算）。蓝牙链路的抖动比有线大一个量级，
/// 而且 HFP 会把采样率压到 16k，延迟线要相应放宽。
- (BOOL)isBluetoothRoute {
  AVAudioSessionRouteDescription *rd = [AVAudioSession sharedInstance].currentRoute;
  NSArray<AVAudioSessionPortDescription *> *ports =
      [rd.outputs arrayByAddingObjectsFromArray:rd.inputs];
  for (AVAudioSessionPortDescription *p in ports) {
    if ([p.portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
        [p.portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
        [p.portType isEqualToString:AVAudioSessionPortBluetoothLE]) {
      return YES;
    }
  }
  return NO;
}

/// 按回调采样率/路由重设恒定延迟：
///   有线 48k  → 60ms（够抹平 26ms 推理块的抖动）
///   蓝牙 HFP  → 90ms（蓝牙链路抖动大，60ms 会掉字）
/// v33：蓝牙那档从 90ms 降到 60ms。真机日志里蓝牙场景下并没有出现"必须垫 90ms
/// 才不断流"的证据，90ms 是拍脑袋给的；现在断流会自适应 +20ms 一档往上加，
/// 所以基准给低一档更合适——垫子不够它自己会长，垫多了没人替它收。
- (void)applyInlineDelayForRate:(int)sr bluetooth:(BOOL)bt {
  int delay = 2880; // 统一 60ms @48k；蓝牙不再单独垫 90ms，靠自适应按需加长
  _zDelayBase = delay;
  if (_zDelay != delay) {
    rb_flog(@"inline：延迟线 %d → %d 样本（%.0fms → %.0fms，蓝牙=%d）",
            _zDelay, delay, _zDelay / 48.0, delay / 48.0, bt ? 1 : 0);
    _zDelay = delay;
  }
}

- (BOOL)startInlineEngine {
  if (_running && _inline) {
    if (_shifter) rb_wsola_set_pitch(_shifter, (float)_pitch);
    rb_flog(@"inline：已在运行，复用 rate=%d 音调=%.1f（不重挂回调）", _sampleRate, _pitch);
    return YES;
  }
  if (_running) [self stopEngine];
  _inline = YES;
  _sampleRate = 48000; // inline 固定 48k；回调里若不一致会打日志并原样放过
  _sessionFixCount = 0;
  _engineRestartFails = 0;
  _lastRepairAt = 0;
  _loggedFirstBuf = NO;
  _zLoggedFirstOut = NO;
  _zCallbacks = 0;
  _zLastSampleRate = 0;
  _zLastChannel = 0;
  _zUnderrun = 0;

  // 这些缓冲现在跨通话复用（stopEngine 不释放），所以只在第一次分配
  _cap = 4096;
  if (!_in16) _in16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_out16) _out16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_nsBuf) _nsBuf = (float *)calloc((size_t)_cap, sizeof(float));
  if (!_zIn) _zIn = (float *)calloc(4096, sizeof(float));
  if (!_zOut) _zOut = (int16_t *)calloc(4096, sizeof(int16_t));
  if (!_zIn48) _zIn48 = (float *)calloc(16384, sizeof(float));
  if (!_zOut48) _zOut48 = (int16_t *)calloc(16384, sizeof(int16_t));
  _zResPhase = 0.0;
  _zOutGain = 1.0;
  _zOutGainSm = 1.0;
  _zInRmsSm = 0.0;
  _zGateSm = 1.0;
  _zLastGateLog = 0.0;
  _zPrevTail = 0.0f;
  _zWasUnderrun = NO;
  _zUnderrunEvents = 0;
  _zUnderrunSeen = 0;
  _agcGain = 1.0;
  _inSumSq = 0.0;
  _inN = 0;
  _outSumSq = 0.0;
  _outN = 0;
  _llvcLoggedBlocks = 0;
  _zCap = 48000; // 1 秒
  if (!_zRing) _zRing = (float *)calloc((size_t)_zCap, sizeof(float));
  _zRead = 0;
  _zCount = 0;
  // 60ms 目标延迟：Llvc 每次产出 26ms，消费粒度 10ms，60ms 足够抹平抖动，
  // 又不至于像原来 100ms 那样让通话明显"对不上嘴"。
  // v33：为什么不再砍到 40ms —— 真机日志里 LLVC 单块峰值 47ms（平均 15.5ms），
  // 40ms 的垫子连一次峰值都吃不下，会把 v22 好不容易消掉的断流"咔哒"重新引回来。
  // 断流的听感代价（电流音）远大于 20ms 的延迟收益，所以基准保持 60ms。
  _zDelay = 2880;
  _zDelayBase = 2880;
  _zLastUnderrunAt = 0;
  if (!_in16 || !_out16 || !_nsBuf || !_zIn || !_zOut || !_zRing || !_zIn48 || !_zOut48) {
    rb_flog(@"inline：缓冲分配失败");
    _running = NO;
    return NO;
  }

  if (_shifter) rb_wsola_destroy(_shifter);
  _shifter = rb_wsola_create(_sampleRate, (float)_pitch);
  if (!_shifter) {
    rb_flog(@"inline：WSOLA 创建失败");
    _running = NO;
    return NO;
  }

  if (_ns) {
    rb_ns_destroy(_ns);
    _ns = NULL;
  }
  _ns = rb_ns_create(_sampleRate);
  if (_ns) {
    rb_ns_set_enabled(_ns, _nsOn ? 1 : 0);
    rb_ns_set_level(_ns, _nsLevel);
  }

  [self switchVoice:_voice];

  _running = YES;

  // 关键：会话看门狗原来只在 startEngine（AVAudioEngine 那条老链路）末尾启动，
  // 而 inline 模式根本不走 startEngine —— 等于现在 B 端唯一在用的这条链路
  // 全程没有"category 被改成 SoloAmbient 就抢回来"的保护。真机上接听时
  // audioplayers 停铃声把会话打回 SoloAmbient，就会出现"拉流 Playing、
  // 首帧已到、但一声不响"。这里把看门狗一起拉起来（函数内部幂等）。
  [self startSessionWatch];

  if (![self rb_attachZegoInlineHandler]) {
    rb_flog(@"inline：挂不上 Zego 采集回调（拿不到 ZegoExpressEngine / 配置对象）");
    _running = NO;
    return NO;
  }
  rb_flog(@"inline：已挂上 Zego 采集处理回调（48k 单声道，目标延迟 %.0fms）", _zDelay / 48.0);
  rb_log_footprint(@"inline 就绪");
  return YES;
}

// Zego 采集回调：进来的永远是 16bit PCM。这里把它换成变声后的数据。
// 注意：本回调在实时线程上，除了 memcpy 级别的活，别的都不要干。
- (void)onProcessCapturedAudioData:(unsigned char *)data
                        dataLength:(unsigned int)dataLength
                             param:(id)param
                         timestamp:(double)timestamp {
  if (!_inline || !_running || data == NULL || dataLength < 2) return;
  // 格式每帧都读：蓝牙耳机接通/断开、有线插拔都会在不重启通话的情况下
  // 把采样率从 48k 换成 16k（HFP），只读一次就会把 16k 的数据当 48k 解析，
  // 出来是倍速怪声。KVC 一次几十微秒，100Hz 调用完全吃得下。
  int sr = _zLastSampleRate;
  int ch = _zLastChannel;
  {
    int nsr = sr, nch = ch;
    // valueForKey 会把 int 装箱成 NSNumber（autorelease）。这个回调跑在 Zego 的
    // 音频线程上，那类线程不一定挂了 autorelease pool，每秒 100 次的小对象就会
    // 一直攒到通话结束——长通话里是几十 MB 的隐性增长。这里自带一个池。
    @autoreleasepool {
      @try {
        if (param) {
          id v = [param valueForKey:@"sampleRate"];
          if (v) nsr = [v intValue];
          id c = [param valueForKey:@"channel"];
          if (c) nch = [c intValue];
        }
      } @catch (NSException *e) {
      }
    }
    if (nch < 1) nch = 1;
    sr = nsr;
    ch = nch;
  }
  if (sr != _zLastSampleRate || ch != _zLastChannel) {
    BOOL first = (_zLastSampleRate == 0);
    _zLastSampleRate = sr;
    _zLastChannel = ch;
    _zResPhase = 0.0;
    @synchronized(self) {
      _zRead = 0;
      _zCount = 0;
      // 引擎内部还压着按旧采样率重采样出来的 ~80ms 数据，不清掉会在新格式下
      // 被当成新数据放出去（蓝牙耳机接通那一刻的"倍速/发飘"就是这么来的）。
      if (_llvc) {
        [_engLock lock];
        rb_llvc_reset_ring(_llvc);
        [_engLock unlock];
      }
    }
    [self applyInlineDelayForRate:sr bluetooth:[self isBluetoothRoute]];
    if (first) {
      rb_flog(@"inline：Zego 回调 采样率=%d 声道=%d（之后按这个解析）", sr, ch);
    } else {
      rb_flog(@"inline：回调格式变化 采样率=%d 声道=%d（蓝牙/路由切换），已重置延迟线", sr, ch);
    }
  }
  int16_t *pcm = (int16_t *)data;
  int total = (int)(dataLength / sizeof(int16_t));
  int frames = (ch > 1) ? total / ch : total;
  if (frames <= 0) return;
  if (frames > 16384) return; // 一帧超过 340ms 不合理，直接放过，别越界

  if (_zCallbacks == 0) {
    rb_flog(@"inline：首帧 %d 帧（%.0fms）", frames, sr > 0 ? frames * 1000.0 / sr : 0.0);
  }
  _zCallbacks++;
  if (_zCallbacks % 300 == 0) {
    // 同上：格式化字符串也是 autorelease 对象，音频线程上一样要自带池
    @autoreleasepool {
      rb_flog(@"inline 健康 回调=%d 次 采样率=%d 断流=%d 次 延迟=%.0fms 增益=%.2f",
              _zCallbacks, sr, _zUnderrunEvents, _zDelay / 48.0, _zOutGainSm);
    }
  }
  // ---- 采样率对齐 ----
  // Zego 内部采集不保证 48k（可能按 16k 出回调），而整条变声链路是 48k。
  // 整数倍换算最省事也最准：16k 每个样本重复 3 次 → 48k，回程每 3 个取 1 个，
  // 等于原样还原，不会因为插值把语音磨糊。非整数倍（44100）走相位插值。
  const int kChunk = 960; // 20ms @48k
  const int cap48 = 16384;
  int n48 = 0;
  if (sr == 48000) {
    n48 = frames;
    if (n48 > cap48) return;
    for (int i = 0; i < n48; i++) _zIn48[i] = (float)pcm[i * ch] / 32768.0f;
  } else if (sr > 0 && 48000 % sr == 0) {
    int R = 48000 / sr;
    n48 = frames * R;
    if (n48 > cap48) return;
    for (int i = 0; i < frames; i++) {
      float v = (float)pcm[i * ch] / 32768.0f;
      for (int r = 0; r < R; r++) _zIn48[i * R + r] = v;
    }
  } else if (sr > 0) {
    // 非整数倍：相位累加 + 线性插值
    double step = (double)sr / 48000.0;
    n48 = (int)((frames - _zResPhase) / step) + 1;
    if (n48 <= 0 || n48 > cap48) return;
    for (int k = 0; k < n48; k++) {
      double pos = _zResPhase + k * step;
      int i0 = (int)pos;
      if (i0 >= frames) i0 = frames - 1; // pos 可能正好落在 frames 上，夹回来
      if (i0 < 0) i0 = 0;
      double fr = pos - i0;
      if (fr < 0) fr = 0;
      if (fr > 1) fr = 1;
      int i1 = i0 + 1 < frames ? i0 + 1 : frames - 1;
      float a = (float)pcm[i0 * ch] / 32768.0f;
      float b = (float)pcm[i1 * ch] / 32768.0f;
      _zIn48[k] = (float)(a + (b - a) * fr);
    }
    _zResPhase = _zResPhase + n48 * step - frames;
    if (_zResPhase < 0) _zResPhase = 0;
  } else {
    return;
  }

  // 自适应延迟：一旦发生断流（推理偶发慢于 26ms），把延迟线临时加长 20ms，
  // 最多加到 120ms。宁可略慢，也不要一块一块地断——断流是"电流声"的另一个来源。
  {
    double now = CFAbsoluteTimeGetCurrent();
    if (_zUnderrunEvents != _zUnderrunSeen) {
      _zUnderrunSeen = _zUnderrunEvents;
      _zLastUnderrunAt = now;
      if (_zDelay < 5760) {
        _zDelay += 960;
        rb_flog(@"inline：检测到断流(第%d次)，延迟线放宽到 %.0fms", _zUnderrunEvents,
                _zDelay / 48.0);
      }
    } else if (_zLoggedFirstOut && _zDelay >= _zDelayBase + 960 &&
               now - _zLastUnderrunAt > 15.0) {
      // 连续 15 秒没断流：说明抖动已经过去了，把多垫的延迟一档一档收回来，
      // 否则一次预热导致的加长会整通跟着走，用户感知就是"一直在拖"。
      // v33：门槛从 base+1920（要垫两级才收）改成 base+960（垫一级就收）。
      // 原来垫了一级 20ms 的，永远达不到 base+40ms 的回落线，这一趟电话就白多 20ms，
      // 而且断流只要零散来几次，延迟只会一路往上爬、从不回头 —— 这就是
      // "越打越慢"的根因。
      _zDelay -= 960;
      if (_zDelay < (_zDelayBase > 0 ? _zDelayBase : 2880)) {
        _zDelay = (_zDelayBase > 0 ? _zDelayBase : 2880);
      }
      _zLastUnderrunAt = now;
      rb_flog(@"inline：15 秒无断流，延迟线收回到 %.0fms", _zDelay / 48.0);
    }
  }

  // 处理：48k 分块喂进去，再从延迟线取出 48k 结果
  int produced = 0;
  for (int off = 0; off < n48; off += kChunk) {
    int take = n48 - off;
    if (take > kChunk) take = kChunk;
    [self handleFloats:_zIn48 + off frames:take];
    [self popInlineOutput:_zOut48 + off count:take];
    produced = off + take;
  }
  (void)produced;

  // 回程：48k → 回调采样率
  if (sr == 48000) {
    // 直接从 _zOut48 写回：原来先拷进 _zOut(4096)，Zego 一旦给>4096 帧就是堆越界写
    for (int i = 0; i < frames; i++) {
      int16_t v = _zOut48[i];
      if (ch == 1) {
        pcm[i] = v;
      } else {
        for (int c = 0; c < ch; c++) pcm[i * ch + c] = v;
      }
    }
  } else if (48000 % sr == 0) {
    int R = 48000 / sr;
    for (int i = 0; i < frames; i++) {
      int16_t v = _zOut48[i * R];
      if (ch == 1) {
        pcm[i] = v;
      } else {
        for (int c = 0; c < ch; c++) pcm[i * ch + c] = v;
      }
    }
  } else {
    // 非整数倍回程：同样按相位取最近点
    double step = (double)sr / 48000.0;
    int max48 = produced > 0 ? produced : 0;
    for (int i = 0; i < frames; i++) {
      int k = (int)(i / step);
      if (k >= max48) k = max48 > 0 ? max48 - 1 : 0;
      int16_t v = _zOut48[k];
      if (ch == 1) {
        pcm[i] = v;
      } else {
        for (int c = 0; c < ch; c++) pcm[i * ch + c] = v;
      }
    }
  }
}

- (void)pushInlineOutput:(const float *)src count:(int)n {
  if (!_zRing || !src || n <= 0) return;
  if (n > _zCap) {
    src += (n - _zCap);
    n = _zCap;
  }
  // 输出电平归一：LLVC 出来的电平天生偏低（真机实测 -33~-43 dBFS，
  // 比输入还低 10 dB 以上），直接推给 Zego，SDK 的 AGC 会一路追着往上拉，
  // 对方听到的就是"忽大忽小 + 发闷"。这里按块算 RMS，慢速往 -18 dBFS 靠。
  if (_zOutGain <= 0.0) _zOutGain = 1.0;
  double rms = 0.0;
  for (int i = 0; i < n; i++) rms += (double)src[i] * (double)src[i];
  rms = sqrt(rms / (double)n);
  // 只在真的有人声时往上调增益：静音块（低于 -50dBFS）不调，改为逐块往 1.0 回收，
// 否则会把 LLVC 的残余底噪一路放大，听起来就是持续的"沙沙电流声"（v32 修正）。
  if (rms > 0.003) {
    double want = 0.125 / rms; // 目标 RMS 0.125 ≈ -18 dBFS
    if (want > 3.5) want = 3.5;
    if (want < 0.6) want = 0.6;
    _zOutGain = _zOutGain * 0.8 + want * 0.2;
    if (_zOutGain > 3.5) _zOutGain = 3.5;
    if (_zOutGain < 0.6) _zOutGain = 0.6;
    static int sGainLog = 0;
    if (++sGainLog % 512 == 0) {
      rb_flog(@"inline 输出归一 块RMS=%.1f dBFS 目标增益=%.2f（%.1f dB）",
              20.0 * log10(rms > 1e-7 ? rms : 1e-7), _zOutGain,
              20.0 * log10(_zOutGain));
    }
  } else {
    // v32：静音块不能"保持原增益"。上一句攒到 3.5 倍（+11dB）就永远挂着，
    // 模型的残余底噪被这 11dB 一直放大 —— 真机日志里采集 -58 dBFS、上行声浪
    // 却有 43.7，就是这么来的。这里每块回收 10%，向 1.0 靠。
    _zOutGain = _zOutGain * 0.9 + 1.0 * 0.1;
  }

  // v32：输入能量门。人没说话时直接把 LLVC 的输出压到 0：
  // LLVC 是 any-to-one 生成模型，静音喂进去也会"编"出一段似人声的东西，
  // 对方听到的就是变声器自己在喘气。开得快（3.5ms）不削句首，收得稍慢（14ms）。
  double gateTarget;
  const double kSil = 0.0022; // ≈ -53 dBFS：确定没人在说话
  const double kOpen = 0.0075; // ≈ -42 dBFS：轻声说话也算
  if (_zInRmsSm <= kSil) {
    gateTarget = 0.0;
  } else if (_zInRmsSm >= kOpen) {
    gateTarget = 1.0;
  } else {
    gateTarget = (_zInRmsSm - kSil) / (kOpen - kSil);
  }
  if (_zGateSm < 0.0 || _zGateSm > 1.0) _zGateSm = gateTarget;

  @synchronized(self) {
    if (_zCount + n > _zCap) {
      int drop = _zCount + n - _zCap;
      if (drop > _zCount) drop = _zCount;
      _zRead = (_zRead + drop) % _zCap;
      _zCount -= drop;
      _zUnderrun += drop;
      // 丢掉最旧数据 = 接缝处一定爆音，让下次取数做一次淡入
      _zWasUnderrun = YES;
    }
    int w = (_zRead + _zCount) % _zCap;
    // 逐样本一阶平滑（时间常数约 25ms）。原来是"每个块直接换一个增益"，
    // 块长 100ms、增益能跳 5 倍，听感就是"滋啦滋啦"的电流声/抽气声。
    for (int i = 0; i < n; i++) {
      _zOutGainSm += (_zOutGain - _zOutGainSm) * 0.0008;
      // 门比增益快得多：开门 0.006（≈3.5ms），关门 0.0015（≈14ms）
      double coef = (gateTarget > _zGateSm) ? 0.006 : 0.0015;
      _zGateSm += (gateTarget - _zGateSm) * coef;
      double g = _zOutGainSm * _zGateSm;
      double v = (double)src[i] * g;
      // v32：这里是硬限幅（|v|>0.98 直接拍平），真机日志里出现过"上行声浪 88.3"
      // —— 归一增益把峰顶推到接近满刻度，硬拍平的方波边沿听在 A 端就是持续的
      // 破音/电流。改成 0.7 起拐、0.98 封顶的三次软膝限幅，代价是每次乘法。
      double a = (v < 0) ? -v : v;
      if (a > 0.7) {
        double t = (a - 0.7) / 0.30;
        if (t > 1.0) t = 1.0;
        double comp = 0.7 + 0.28 * (1.5 * t - 0.5 * t * t * t);
        v = (v < 0) ? -comp : comp;
      }
      _zRing[w] = (float)v;
      if (++w == _zCap) w = 0;
    }
    _zCount += n;
  }
}

/// 恒延迟取数：缓冲不够 _zDelay 就先出静音，绝不把时间轴拉歪。
- (int)popInlineOutput:(int16_t *)dst count:(int)n {
  int got = 0;
  @synchronized(self) {
    if (_zRing && _zCount >= _zDelay + n) {
      int r = _zRead;
      for (int i = 0; i < n; i++) {
        float v = _zRing[r];
        if (++r == _zCap) r = 0;
        if (v > 0.999f) v = 0.999f;
        if (v < -0.999f) v = -0.999f;
        dst[i] = (int16_t)(v * 32767.0f);
      }
      _zRead = r;
      _zCount -= n;
      got = n;
      // 从断流里恢复：头 6ms 从上一个样本淡入，避免波形硬接造成的"咔哒"。
      // 断流多、恢复得多，一串咔哒听在耳朵里就是"电流声"。
      if (_zWasUnderrun) {
        _zWasUnderrun = NO;
        int fade = n < 288 ? n : 288;
        for (int i = 0; i < fade; i++) {
          float a = (float)i / (float)fade;
          float v = _zPrevTail * (1.0f - a) + (float)dst[i] * a;
          if (v > 0.999f) v = 0.999f;
          if (v < -0.999f) v = -0.999f;
          dst[i] = (int16_t)(v * 32767.0f);
        }
      }
      _zPrevTail = (float)dst[n - 1] / 32767.0f;
      if (!_zLoggedFirstOut) {
        _zLoggedFirstOut = YES;
        rb_flog(@"inline：开始出变声后的声音（恒定延迟 %.0fms）", _zDelay / 48.0);
      }
    } else {
      _zUnderrun += n;
      // 关键：起通话的头 80~100ms 里 _zRing 还没攒够 _zDelay，必然会"断"几次，
      // 那是设计内的预热，不是掉音。原来把它也算事件，结果每一通电话刚开始
      // 延迟线就被顶到 120ms，整通都多拖 60ms。出过声之后才计。
      if (_zLoggedFirstOut) _zUnderrunEvents++;
      _zWasUnderrun = YES;
    }
  }
  if (got == 0) {
    // 断流：不直接塞零（零和上一块的尾部接不上，每断一次就是一声"啪"），
    // 改成从上一个样本线性衰减到 0。
    float tail = _zPrevTail;
    for (int i = 0; i < n; i++) {
      float a = 1.0f - (float)(i + 1) / (float)n;
      dst[i] = (int16_t)(tail * a * 32767.0f);
    }
    _zPrevTail = 0.0f;
  }
  return got;
}

- (BOOL)startEngine {
  return [self startEngineWithSessionSetup:YES];
}

- (BOOL)startEngineWithSessionSetup:(BOOL)doSessionSetup {
  if (_running && _engine) {
    // 预热已经起好引擎：这里只做音调同步，不能再 setActive —— Zego 此刻正在
    // 为自己那套 IO 激活会话，两边同时 setActive 会互相等，主线程被看门狗打死就是闪退。
    if (_shifter) {
      rb_wsola_set_pitch(_shifter, (float)_pitch);
    }
    rb_flog(@"引擎已在运行，复用 rate=%d，音调同步为 %.1f 半音（不重复激活会话）",
            _sampleRate, _pitch);
    return YES;
  }
  if (_running) return YES;

  _sessionFixCount = 0;
  _engineRestartFails = 0;
  _lastRepairAt = 0;
  rb_flog(@"startEngine 开始（麦克风权限=%d，0=未决 1=拒绝 2=允许）",
          rb_perm_int());
  rb_log_footprint(@"起引擎前");
  NSError *err = nil;
  if (doSessionSetup) {
    // 只有第一次起引擎（接听前）才动会话。通话中重启引擎一律不碰会话，
    // 否则 setActive/setCategory 会把 Zego 正在用的输出单元拆掉重建，
    // 表现就是对方的声音一声都没有。
    [self applySessionCategory:YES];
  }

  _engine = [[AVAudioEngine alloc] init];
  if (!_engine) return NO;

  AVAudioInputNode *input = [_engine inputNode];

  // 系统级 VPIO：自带 AEC/AGC/NS。
  // 切到 Zego 自定义采集后，Zego 的 3A 不再作用于此链路，必须在这里补上。
  if (@available(iOS 13.0, *)) {
    if (!_vpioWanted) {
      // VoiceProcessingIO 会独占 I/O 单元。真机 09:31 的日志：拉流 Playing、
      // 路由 Receiver、系统音量 1.00，却一声都听不到——Zego 自己的播放被 VPIO
      // 掐掉了。先关掉换回正常通话，回声后面单独治。
      rb_flog(@"VPIO 已按开关关闭：裸采集（AEC 交给 Zego 侧）");
    } else {
      NSError *vpErr = nil;
      rb_flog(@"开始启用 VPIO");
      if ([input setVoiceProcessingEnabled:YES error:&vpErr]) {
        // AGC 必须留开：关掉之后 VPIO 不再把话筒抬到可用电平，采集只剩底噪级，
        // 对面听着像"没声音"，这点电平进 LLVC 又会被硬放大成电音。
        if ([input respondsToSelector:@selector(setVoiceProcessingAGCEnabled:)]) {
          [input setVoiceProcessingAGCEnabled:YES];
          rb_flog(@"VPIO 已启用（AEC + 系统 AGC 开）");
        } else {
          rb_flog(@"VPIO 已启用（系统 AEC/AGC/NS 默认）");
        }
      } else if (vpErr) {
        rb_flog(@"VPIO 启用失败: %@", vpErr.localizedDescription);
      } else {
        rb_flog(@"VPIO 启用失败（无错误信息）");
      }
    }
  }

  AVAudioFormat *fmt = [input inputFormatForBus:0];
  if (!fmt || fmt.channelCount == 0 || fmt.sampleRate <= 0) {
    _engine = nil;
    return NO;
  }

  if (_shifter) {
    rb_wsola_destroy(_shifter);
  }
  _sampleRate = (int)fmt.sampleRate;

  // 采样率不是 48000 时不再重建引擎（重建会重置 VPIO 和整个音频链路，
  // 通话中那一下直接让对方的声音消失）。改成：这一通不加载 LLVC，
  // 用 WSOLA 顶着；WSOLA 本身是按实际采样率建的，不会走音。
  if (_sampleRate != 48000) {
    rb_flog(@"采集格式 %d Hz 不是 48000：这一通不加载 LLVC（避免走音），走 WSOLA", _sampleRate);
  }

  _shifter = rb_wsola_create(_sampleRate, (float)_pitch);
  if (!_shifter) {
    _engine = nil;
    return NO;
  }

  [self switchVoice:_voice];

  // 降噪：放在 WSOLA / RVC 之前，先把底噪压掉，升调后就不会连底噪一起放大
  if (_ns) {
    rb_ns_destroy(_ns);
    _ns = NULL;
  }
  _ns = rb_ns_create(_sampleRate);
  if (_ns) {
    rb_ns_set_enabled(_ns, _nsOn ? 1 : 0);
    rb_ns_set_level(_ns, _nsLevel);
  }

  _cap = 4096;
  if (!_in16) _in16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_out16) _out16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  if (!_nsBuf) _nsBuf = (float *)calloc((size_t)_cap, sizeof(float));

  // 耳返通道：把变声后的 PCM 从本机扬声器/听筒放出来。
  // 单独挂一个 player node 进 mainMixer，和采集共用同一个 engine，
  // 不额外占用一套 I/O。
  if (!_playFmt) {
    _playFmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:fmt.sampleRate
                                                             channels:1];
  }
  if (!_playFmt) {
    _engine = nil;
    return NO;
  }
  // 起引擎时一律只建「纯采集」图，绝不挂 player。
  // 一旦挂上，AVAudioEngine 就从纯采集变成全双工，会和 Zego 的远端播放抢同一套
  // 音频 IO（v16 真机：客户端起引擎 → 右侧声浪恒 0.0，双方全哑）。
  // 耳返只在用户真的打开时由 setSidetone 动态 attach（见下）。
  // 注意：这里不看 _sidetoneOn —— 它可能是上一通遗留的 YES，照着建就又变全双工了。

  __weak RbVoicePlugin *weakSelf = self;
  [input installTapOnBus:0
               bufferSize:480
                   format:fmt
                    block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
    @autoreleasepool {
      RbVoicePlugin *strong = weakSelf;
      if (!strong || !strong->_running) return;
      [strong handleBuffer:buffer];
    }
  }];

  [_engine prepare];
  _running = YES;
  [_engine startAndReturnError:&err];
  if (err) {
    rb_flog(@"引擎启动失败: %@", err.localizedDescription);
    [input removeTapOnBus:0];
    _engine = nil;
    _running = NO;
    if (_shifter) {
      rb_wsola_destroy(_shifter);
      _shifter = NULL;
    }
    return NO;
  }
  rb_flog(@"引擎启动完成 rate=%d 耳返=%@ 输出=%d（0=仅采集，不占输出通道）",
          _sampleRate, _sidetoneOn ? @"待打开" : @"关", _selfPlayer ? 1 : 0);
  [self startSessionWatch];
  rb_log_footprint(@"起引擎后");
  return YES;
}

// ---------------- LLVC 输入电平归一 ----------------

/// LLVC 是 any-to-one，训练语料电平是固定的，喂进去的电平偏了音色就崩：
/// 低电平会被模型硬放大成电音，高电平又被输出限幅压扁。系统 AGC 的落点
/// 各机型各家环境都不一样，这里在进模型前再拉一次，目标 -20 dBFS。
/// 慢速平滑（每块 5%，约 2 秒收敛），不会出抽吸感。
- (void)normalizeForLlvc:(const float *)in count:(int)n out:(float *)dst {
  double sq = 0.0;
  for (int i = 0; i < n; i++) sq += (double)in[i] * (double)in[i];
  double rms = (n > 0) ? sqrt(sq / (double)n) : 0.0;
  // v32：门控用的"人到底有没有在说话"，必须取乘输入增益之前的原始电平。
  // 取完输入增益后的值会被 _agcGain 抬到 -20dBFS，门就永远是开的。
  // 上升快（0.5）、下落慢（0.2）：句首不被削，句尾跟着收。
  if (rms > _zInRmsSm) {
    _zInRmsSm += (rms - _zInRmsSm) * 0.5;
  } else {
    _zInRmsSm += (rms - _zInRmsSm) * 0.2;
  }
  // 只在"确实有人在说话"时调整：低于 -46dBFS 当静音处理，免得把底噪抬成噪音
  if (rms > 0.005) {
    double target = 0.10; // -20 dBFS
    double g = target / rms;
    if (g < 0.5) g = 0.5;
    // 补偿上限从 8 倍(+18dB) 收到 3 倍(+9.5dB)：8 倍是拿"听得见"换"底噪一起放大"，
    // 模型吃进抬了 18dB 的底噪，出来就是持续的电流声。
    if (g > 3.0) g = 3.0;
    if (_agcGain < 0.01) _agcGain = g;
    _agcGain += (g - _agcGain) * 0.12;
  }
  float gg = (_agcGain > 0.01) ? (float)_agcGain : 1.0f;
  for (int i = 0; i < n; i++) {
    float v = in[i] * gg;
    if (v > 0.99f) v = 0.99f;
    if (v < -0.99f) v = -0.99f;
    dst[i] = v;
  }
}

// ---------------- 耳返 ----------------

/// 把一帧变声后的 PCM 排进本地播放器。
/// 只在用户开了耳返时执行；积压超过 250ms 就丢掉这一帧，宁可少一段也不越拖越久。
- (void)feedSidetone:(const int16_t *)pcm count:(int)n {
  if (!_sidetoneOn || !_playFmt || n <= 0) return;
  // 这个方法跑在采集中断线程 / RVC 队列上，而开耳返会从 _engineQueue
  // attach/detach 同一个 node —— 必须用同一把锁，否则 iOS 上直接抛异常。
  @synchronized(self) {
    if (!_selfPlayer) return;
  if (_sidPending > _sampleRate / 4) return;
  AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_playFmt
                                                        frameCapacity:(AVAudioFrameCount)n];
  if (!buf || !buf.floatChannelData) return;
  buf.frameLength = (AVAudioFrameCount)n;
  float *dst = buf.floatChannelData[0];
  for (int i = 0; i < n; i++) dst[i] = (float)pcm[i] / 32768.0f;
  _sidPending += n;
  __weak RbVoicePlugin *weakSelf = self;
  [_selfPlayer scheduleBuffer:buf completionHandler:^{
    RbVoicePlugin *st = weakSelf;
    if (st) st->_sidPending -= n;
  }];
  }
}

/// 自检音：接听后放一声 880Hz/250ms。
/// 听不到这一声，说明本机输出链路（会话/路由/设备）有问题，跟对方无关；
/// 听得到但对方没声，就把责任明确划到对方的发送端。
/// v18：改用独立的 AVAudioPlayer + 临时 WAV，不再依赖采集引擎的 player node。
/// 因为 v17 起引擎默认只建采集图，player node 不存在，旧实现会永远「跳过」。
- (void)playProbe {
  dispatch_async(_engineQueue, ^{
    const int sr = 48000;
    const int n = sr / 4;            // 250ms
    const int fade = sr / 50;        // 20ms
    NSMutableData *wav = [NSMutableData data];
    // WAV 头（16bit / 单声道 / 48k）
    uint32_t chunkSize = 36 + n * 2;
    uint32_t fmtLen = 16;
    uint16_t fmt = 1, ch = 1, bps = 16;
    uint32_t byteRate = sr * ch * bps / 8;
    uint16_t align = ch * bps / 8;
    uint32_t dataLen = n * 2;
    [wav appendBytes:"RIFF" length:4];
    [wav appendBytes:&chunkSize length:4];
    [wav appendBytes:"WAVEfmt " length:8];
    [wav appendBytes:&fmtLen length:4];
    [wav appendBytes:&fmt length:2];
    [wav appendBytes:&ch length:2];
    [wav appendBytes:&sr length:4];
    [wav appendBytes:&byteRate length:4];
    [wav appendBytes:&align length:2];
    [wav appendBytes:&bps length:2];
    [wav appendBytes:"data" length:4];
    [wav appendBytes:&dataLen length:4];
    for (int i = 0; i < n; i++) {
      double t = (double)i / (double)sr;
      float env = 1.0f;
      if (i < fade) env = (float)i / (float)fade;
      if (i > n - fade) env = (float)(n - i) / (float)fade;
      int16_t v = (int16_t)(0.22f * env * sin(2.0 * M_PI * 880.0 * t) * 32767.0f);
      [wav appendBytes:&v length:2];
    }
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"rb_probe.wav"];
    if (![wav writeToFile:path atomically:YES]) {
      rb_flog(@"自检音失败：临时 WAV 写不进去");
      return;
    }
    NSError *e = nil;
    self->_probePlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path]
                                                                error:&e];
    if (!self->_probePlayer) {
      rb_flog(@"自检音失败：%@", e.localizedDescription);
      return;
    }
    self->_probePlayer.volume = 1.0;
    [self->_probePlayer play];
    rb_flog(@"自检音已播放 880Hz/250ms（独立播放器，听不到=本机输出链路坏了）");
  });
}

// ---------------- 采集回调 ----------------

- (void)handleBuffer:(AVAudioPCMBuffer *)buffer {
  int frames = (int)buffer.frameLength;
  if (frames <= 0) return;
  if (!buffer.floatChannelData) return;
  const float *src = buffer.floatChannelData[0];

  // iOS 12 的输入节点不理 bufferSize，一次就丢 4800 帧（100ms）过来；
  // 而 WSOLA / RVC / LLVC 的内部缓冲都按 20ms 以内设计。直接把 4800 帧
  // 塞进 rb_wsola_process 会踩坏它的内部缓冲——真机崩溃现场就是这个：
  //   Thread 30 Crashed，rb_voice +51388 / +53652 / +53792，
  //   上层是 AVFAudio 的 RealtimeMessenger.mServiceQueue，SIGSEGV。
  // 统一在入口切成 ≤960 帧（20ms @48k）再往下走，三条路径都受益。
  const int kChunk = 960;
  if (frames <= kChunk) {
    [self handleFloats:src frames:frames];
    return;
  }
  for (int off = 0; off < frames; off += kChunk) {
    int n = frames - off;
    if (n > kChunk) n = kChunk;
    [self handleFloats:src + off frames:n];
  }
}

- (void)handleFloats:(const float *)src frames:(int)frames {

  // 采集电平观测：太低对面听不见，太高 LLVC 会被压出电音。每 3 秒报一次均值。
  {
    double sq = 0.0;
    for (int i = 0; i < frames; i++) sq += (double)src[i] * (double)src[i];
    _inSumSq += sq;
    _inN += frames;
    if (_inN >= 48000) {
      double rms = sqrt(_inSumSq / (double)_inN);
      double db = 20.0 * log10(rms > 1e-7 ? rms : 1e-7);
      rb_flog(@"采集电平 RMS=%.1f dBFS（-45以下对面基本听不见，-12以上容易压爆）", db);
      _inSumSq = 0.0;
      _inN = 0;
    }
  }
  if (!_loggedFirstBuf) {
    _loggedFirstBuf = YES;
    BOOL viaRvc = (_rvcReady && _rvc);
    BOOL viaLlvc = (_llvcReady && _llvc);
    rb_flog(@"收到第一帧麦克风数据 frames=%d 路径=%@ 音色=%@ 降噪=%d/%d 音调=%.1f半音",
            frames,
            viaLlvc ? @"LLVC(延迟约35ms)" : (viaRvc ? @"RVC(延迟约2.3s)" : @"WSOLA(延迟约40ms)"),
            _voice.length ? _voice : @"-", _nsOn, _nsLevel, _pitch);
    if (viaRvc) {
      // 通话里 2.3 秒延迟没法对话，提前喊一声，免得又被当成"卡顿"排查
      rb_flog(@"警告：当前走端侧 RVC，单句需凑满一片(2.32s)才出音，实时通话建议改用 LLVC 音色或音高预设");
    }
    rb_log_footprint(@"首帧");
  }

  // 降噪在源头做：WSOLA 升调会把底噪一起抬上去，RVC 也一样。
  // 但 LLVC 不走这条：模型吃的是干净语料，前面再削一遍谱包络，
  // 气息和泛音没了，出来就是"闷、糊、像变声器"。降噪只留给老链路。
  BOOL llvcOn = (_llvcReady && _llvc);
  const float *proc = src;
  if (_ns && _nsBuf && !llvcOn) {
    rb_ns_process(_ns, src, _nsBuf, frames);
    proc = _nsBuf;
  }

  if (frames > _cap) {
    int newCap = frames * 2;
    // 三个 realloc 必须逐个落地再判：连在一起写"先都 realloc 再一起判断"的话，
    // 第一个成功、第二个失败时旧指针已经被 free，而我们 return 之前没把新指针
    // 赋回去 —— 之后 _in16 就是野指针，下一次回调写进去直接崩（或 double free）。
    int16_t *a = (int16_t *)realloc(_in16, (size_t)newCap * sizeof(int16_t));
    if (!a) return;
    _in16 = a;
    int16_t *b = (int16_t *)realloc(_out16, (size_t)newCap * sizeof(int16_t));
    if (!b) return; // _in16 已升级，_cap 未变，本轮放弃处理但状态是自洽的
    _out16 = b;
    float *c = (float *)realloc(_nsBuf, (size_t)newCap * sizeof(float));
    if (!c) return;
    _nsBuf = c;
    _cap = newCap;
  }

  if ((_rvcReady && _rvc) || (_llvcReady && _llvc)) {
    if (llvcOn && _nsBuf) {
      // LLVC 走这个：先把电平拉到 -20 dBFS 再进模型
      [self normalizeForLlvc:proc count:frames out:_nsBuf];
      [self enqueueFloats:_nsBuf count:frames];
    } else {
      [self enqueueFloats:proc count:frames];
    }
    return;
  }

  if (!_shifter) return;

  for (int i = 0; i < frames; i++) {
    float v = proc[i];
    if (v > 0.999f) v = 0.999f;
    if (v < -0.999f) v = -0.999f;
    _in16[i] = (int16_t)(v * 32767.0f);
  }

  CFTimeInterval t0 = CFAbsoluteTimeGetCurrent();
  // 分块喂：rb_wsola 内部输入环只有 IN_CAP=4096，Zego 在某些机型/采样率下
  // 一次给 4800 帧，多出来的部分会被它静默丢掉（不报错、不返回错误），
  // 听感就是「上行吞字、一顿一顿」。process 是 1:1 输出，分块拼接是安全的。
  int outFrames = 0;
  {
    const int kFeedMax = 4096;
    for (int off = 0; off < frames; off += kFeedMax) {
      int n2 = frames - off;
      if (n2 > kFeedMax) n2 = kFeedMax;
      outFrames += rb_wsola_process(_shifter, _in16 + off, n2, _out16 + outFrames);
    }
  }
  double costMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
  _wsolaMsTotal += costMs;
  _wsolaBlocks++;
  if (costMs > _wsolaMaxMs) _wsolaMaxMs = costMs;
  if (_wsolaBlocks % 300 == 0) {
    // 300 块 × 10ms = 3 秒实时；平均耗时必须远小于 10ms，否则一定积压
    rb_flog(@"WSOLA 路径 平均%.2fms 峰值%.2fms / 块(预算10ms) 降噪=%d/%d",
            _wsolaMsTotal / 300.0, _wsolaMaxMs, _nsOn, _nsLevel);
    _wsolaMsTotal = 0;
    _wsolaBlocks = 0;
    _wsolaMaxMs = 0;
  }
  if (outFrames <= 0) return;

  [self feedSidetone:_out16 count:outFrames];

  if (_inline) {
    // inline：结果直接进延迟线，由 Zego 采集回调取走，不再走 Dart 中转。
    // 原来这里固定只取前 1024 个样本，而 Zego 在部分机型/采样率下一次回调
    // 是 4800 帧（100ms）——等于每帧丢掉 79% 的音频，上行严重吞字，
    // 延迟线还一路欠载（听着就是忽断忽续 + 电流感）。这里改成按 1024 分块推。
    float tmp[1024];
    for (int off2 = 0; off2 < outFrames; off2 += 1024) {
      int m = outFrames - off2;
      if (m > 1024) m = 1024;
      for (int i = 0; i < m; i++) tmp[i] = (float)_out16[off2 + i] / 32768.0f;
      [self pushInlineOutput:tmp count:m];
    }
    return;
  }

  NSData *payload = [NSData dataWithBytes:_out16
                                   length:(NSUInteger)outFrames * sizeof(int16_t)];
  // 原来投到 main queue：界面一帧卡住（列表滚动、弹窗动画），PCM 就排队，
  // 玩家听到的是越来越长的延迟。改到专用串行队列，音频链路和 UI 彻底解耦。
  FlutterMethodChannel *ch = _channel;
  dispatch_async(_pcmQueue, ^{
    if (ch) [ch invokeMethod:@"pcm" arguments:payload];
  });
}

// ---------------- RVC 工作线程 ----------------

- (void)enqueueFloats:(const float *)src count:(int)frames {
  @synchronized(self) {
    // 积压上限 4 秒（48k）：端侧推理万一跟不上，丢最旧的，别把内存顶爆被系统杀掉
    const int maxPend = 48000 * 4;
    if (_pendN + frames > maxPend) {
      int drop = _pendN + frames - maxPend;
      if (drop > _pendN) drop = _pendN;
      if (drop > 0) {
        memmove(_pend, _pend + drop, (size_t)(_pendN - drop) * sizeof(float));
        _pendN -= drop;
        _rvcDropped += drop;
      }
    }
    if (_pendCap < _pendN + frames) {
      int n = (_pendN + frames) * 2;
      float *p = (float *)realloc(_pend, (size_t)n * sizeof(float));
      if (!p) return;
      _pend = p;
      _pendCap = n;
    }
    memcpy(_pend + _pendN, src, (size_t)frames * sizeof(float));
    _pendN += frames;
    if (_busy) return;
    _busy = YES;
  }
  __weak RbVoicePlugin *weakSelf = self;
  dispatch_async(_rvcQueue, ^{
    [weakSelf drainRvc];
  });
}

// 当前引擎（RVC 或 LLVC）还有多少 48k 样本可读
- (int)enginePending {
  @synchronized(self) {
    if (_llvcReady && _llvc) return rb_llvc_pending(_llvc);
    if (_rvcReady && _rvc) return rb_rvc_pending(_rvc);
    return 0;
  }
}

// 当前引擎还没凑满一片的样本数
- (int)enginePartial {
  @synchronized(self) {
    if (_llvcReady && _llvc) return rb_llvc_partial(_llvc);
    if (_rvcReady && _rvc) return rb_rvc_partial(_rvc);
    return 0;
  }
}

- (void)drainRvc {
  int guard = 0;
  // RVC 一句需要 2.32 秒才凑满一片，之后还要把结果慢慢抽出来，
  // 所以循环上限比 WSOLA 大：一片最多吐出 57 个 100ms 块。
  while (guard++ < 600) {
    float in[RB_WORK_CHUNK];
    int n = 0;
    BOOL flushNow = NO;
    @synchronized(self) {
      if (!_running || !((_rvcReady && _rvc) || (_llvcReady && _llvc))) {
        _busy = NO;
        return;
      }
      if (_pendN > 0) {
        n = _pendN < RB_WORK_CHUNK ? _pendN : RB_WORK_CHUNK;
        memcpy(in, _pend, (size_t)n * sizeof(float));
        memmove(_pend, _pend + n, (size_t)(_pendN - n) * sizeof(float));
        _pendN -= n;
        _lastInTime = CFAbsoluteTimeGetCurrent();
      } else if ([self enginePending] <= 0) {
        if ([self enginePartial] > 0 &&
            (CFAbsoluteTimeGetCurrent() - _lastInTime) > 0.12) {
          flushNow = YES; // 用户停下来了：把不满一片的余量补零算掉，短句才出音
        } else {
          _busy = NO;
          return;
        }
      }
    }

    float out[RB_WORK_CHUNK * 2];
    int outN = 0;
    CFTimeInterval t0 = CFAbsoluteTimeGetCurrent();
    // v25：这里原来是用 @synchronized(self) 圈住整段推理（LLVC 一块 26ms，峰值 200ms+），
    // 而 Zego 的采集回调（pushInlineOutput/popInlineOutput）也要抢同一把锁 ——
    // 等于每 26ms 就把音频线程堵死一次，SDK 侧只能加大缓冲，这就是"越用越延迟"。
    // 改成专门的 _engLock：只和"引擎销毁/换音色"互斥，推理期间采集回调照常跑。
    // 锁序永远是 self → _engLock，不会反着来。
    rb_llvc *llvc = NULL;
    rb_rvc *rvc = NULL;
    [_engLock lock];
    llvc = _llvc;
    rvc = _rvc;
    @try {
      if (flushNow) {
        if (llvc) {
          rb_llvc_flush(llvc);
        } else if (rvc) {
          rb_rvc_flush(rvc);
        }
        _rvcFlush++;
        outN = 0;
      } else if (llvc) {
        if (!_llvcPrimed) {
          // 先只喂不取，把环形缓冲攒到 RB_LLVC_PRIME 再开始出声
          if (n > 0) rb_llvc_process(llvc, in, n, NULL, 0);
          int buf = rb_llvc_pending(llvc);
          if (buf >= RB_LLVC_PRIME) {
            _llvcPrimed = YES;
            rb_flog(@"LLVC 预灌完成 缓冲=%d（%.0fms）", buf, buf / 48.0);
          }
          outN = 0;
        } else {
          outN = rb_llvc_process(llvc, n > 0 ? in : NULL, n, out, RB_WORK_CHUNK * 2);
        }
      } else if (rvc) {
        outN = rb_rvc_process(rvc, n > 0 ? in : NULL, n, out, RB_WORK_CHUNK * 2);
      }
    } @catch (NSException *e) {
      NSLog(@"[RbVoice] 处理异常: %@", e.reason);
      outN = 0;
    }
    [_engLock unlock];
    CFTimeInterval dt = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
    _rvcMsTotal += dt;
    _rvcBlocks++;
    if (_rvcBlocks % 40 == 0) {
      // 每 40 块汇报：单块 ms / RTF（>1 说明跑不赢实时，会卡顿断续）
      double rtf = (_rvcMsTotal / 40.0) / (RB_WORK_CHUNK / 48.0);
      rb_flog(@"RTF=%.2f 单块=%.0fms 丢弃样本=%d 积压=%d flush=%d",
              rtf, _rvcMsTotal / 40.0, _rvcDropped, _pendN, _rvcFlush);
      rb_log_footprint(@"推理中");
      _rvcMsTotal = 0.0;
      _rvcBlocks = 0;
    }
    if (outN <= 0) continue;
    {
      double sq = 0.0;
      for (int i = 0; i < outN; i++) sq += (double)out[i] * (double)out[i];
      _outSumSq += sq;
      _outN += outN;
    }

    // LLVC 的单块耗时单独记一笔：一块只有 26ms 音频，RTF>1 就是 A12 算不过来，
    // 用户那头直接听成断续。每 128 块（约 3.3 秒）报一次。
    if (_llvcReady && _llvc) {
      double avgMs = 0, maxMs = 0;
      int blocks = 0;
      @synchronized(self) {
        rb_llvc_stats(_llvc, &avgMs, &maxMs, &blocks);
      }
      if (blocks >= _llvcLoggedBlocks + 128) {
        _llvcLoggedBlocks = blocks;
        double outRms = _outN > 0 ? sqrt(_outSumSq / (double)_outN) : 0.0;
        double outDb = 20.0 * log10(outRms > 1e-7 ? outRms : 1e-7);
        _outSumSq = 0.0;
        _outN = 0;
        rb_flog(@"LLVC 路径 块数=%d 平均%.1fms 峰值%.1fms /26ms块 RTF=%.2f 缓冲=%.0fms 输出=%.1f dBFS 输入=%.1f dBFS 门=%.2f 输出增益=%.2f",
                blocks, avgMs, maxMs, avgMs / 26.0, rb_llvc_pending(_llvc) / 48.0, outDb,
                20.0 * log10(_zInRmsSm > 1e-7 ? _zInRmsSm : 1e-7), _zGateSm, _zOutGainSm);
        rb_log_footprint(@"LLVC推理中");
      }
    }

    // 切成 20ms 帧回吐，Zego 自定义采集就是这个粒度
    int off = 0;
    while (off < outN) {
      int take = (outN - off < RB_FRAME_OUT) ? (outN - off) : RB_FRAME_OUT;
      int16_t pcm[RB_FRAME_OUT];
      for (int i = 0; i < take; i++) {
        float v = out[off + i];
        if (v > 0.999f) v = 0.999f;
        if (v < -0.999f) v = -0.999f;
        pcm[i] = (int16_t)(v * 32767.0f);
      }
      [self feedSidetone:pcm count:take];
      if (_inline) {
        // inline：写回延迟线，Zego 采集回调会把它当成"采集到的声音"发出去
        float f[RB_FRAME_OUT];
        for (int i = 0; i < take; i++) f[i] = (float)pcm[i] / 32768.0f;
        [self pushInlineOutput:f count:take];
        off += take;
        continue;
      }
      NSData *payload = [NSData dataWithBytes:pcm
                                       length:(NSUInteger)take * sizeof(int16_t)];
      FlutterMethodChannel *ch = _channel;
      dispatch_async(_pcmQueue, ^{
        if (ch) [ch invokeMethod:@"pcm" arguments:payload];
      });
      off += take;
    }
  }
  @synchronized(self) {
    _busy = NO;
  }
}

- (void)stopEngine {
  rb_flog(@"stopEngine 开始");
  // v33：收尾时把这一通的延迟体检结论打一行，下次真机排查直接看这句，
  // 不用再从几百行 RTF 里算。断流次数多 = 垫子不够；一直在 base+40ms = 抖动长。
  if (_zCallbacks > 0) {
    rb_flog(@"inline 收尾 回调=%d 次 最终延迟=%.0fms（基准 %.0fms）断流=%d 次 输出增益=%.2f",
            _zCallbacks, _zDelay / 48.0, _zDelayBase / 48.0, _zUnderrunEvents,
            _zOutGainSm);
  }
  if (_inline) {
    // 顺序很重要：先把闸门关掉（回调进来会立刻 return），再去撤销 SDK 回调，
    // 最后才销毁模型。反过来的话，Zego 音频线程可能在销毁 model 的同时还在跑一条。
    _inline = NO;
    _running = NO;
    [self rb_detachZegoInlineHandler];
    rb_flog(@"inline：已关闭 Zego 采集处理回调");
  }
  _playFmt = nil;
  if (_probePlayer) {
    @try { [_probePlayer stop]; } @catch (NSException *e) {}
    _probePlayer = nil;
  }
  if (_sessionWatch) {
    dispatch_source_cancel(_sessionWatch);
    _sessionWatch = nil;
  }
  if (_selfPlayer) {
    @try {
      [_selfPlayer stop];
    } @catch (NSException *e) {
    }
    _selfPlayer = nil;
  }
  _sidPending = 0;
  if (_engine) {
    @try {
      [_engine.inputNode removeTapOnBus:0];
    } @catch (NSException *e) {
    }
    [_engine stop];
    _engine = nil;
  }
  if (_shifter) {
    rb_wsola_destroy(_shifter);
    _shifter = NULL;
  }
  // 销毁模型要等当前这一块推理跑完（_engLock），但采集回调不参与这把锁，
  // 所以这里最坏只等 26ms，不会像原来那样把音频线程连坐。
  // 锁序统一 self → _engLock（推理线程拿锁时并不持有 self），不会反序。
  @synchronized(self) {
    [_engLock lock];
    if (_rvc) {
      rb_rvc *old = _rvc;
      _rvc = NULL;
      _rvcReady = NO;
      if (old) rb_rvc_destroy(old);
    }
    if (_llvc) {
      rb_llvc *oldL = _llvc;
      _llvc = NULL;
      _llvcReady = NO;
      _llvcPrimed = NO;
      if (oldL) rb_llvc_destroy(oldL);
    }
    [_engLock unlock];
  }
  _rvcReady = NO;
  if (_ns) {
    rb_ns_destroy(_ns);
    _ns = NULL;
  }
  if (_nsBuf) {
    free(_nsBuf);
    _nsBuf = NULL;
  }
  if (_in16) {
    free(_in16);
    _in16 = NULL;
  }
  if (_out16) {
    free(_out16);
    _out16 = NULL;
  }
  if (_zIn) {
    free(_zIn);
    _zIn = NULL;
  }
  if (_zOut) {
    free(_zOut);
    _zOut = NULL;
  }
  // v23：inline 的回调跑在 Zego 的音频线程上，stopEngine 返回的那一刻它可能还在半路。
  // 这里不再 free 这几块缓冲（合计不到 300KB），只复位游标，真正的释放在 dealloc。
  // 原来这里 free 掉 _zRing/_zIn48/_zOut48，理论上存在「挂断瞬间偶发闪退」的窗口。
  _zResPhase = 0.0;
  _zPrevTail = 0.0f;
  _zWasUnderrun = YES;
  @synchronized(self) {
    _zRead = 0;
    _zCount = 0;
    _zUnderrun = 0;
    _zCallbacks = 0;
    _zLoggedFirstOut = NO;
  }
  @synchronized(self) {
    if (_pend) {
      free(_pend);
      _pend = NULL;
    }
    _pendN = 0;
    _pendCap = 0;
    _busy = NO;
  }
  _cap = 0;
  _running = NO;
}

- (void)dealloc {
  // 顺序很重要：先摘回调、停引擎，再释放采集回调会碰到的缓冲。
  // 原来先 free 后 stopEngine，最后那一小段时间里 Zego 音频线程还能读写已释放内存。
  [self stopEngine];
  if (_in16) free(_in16);
  if (_out16) free(_out16);
  if (_nsBuf) free(_nsBuf);
  if (_zIn) free(_zIn);
  if (_zOut) free(_zOut);
  if (_zIn48) free(_zIn48);
  if (_zOut48) free(_zOut48);
  if (_zRing) free(_zRing);
  if (_zRouteObserverOn) {
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:AVAudioSessionRouteChangeNotification
                                                  object:nil];
    _zRouteObserverOn = NO;
  }
}

@end
