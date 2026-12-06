#import "RbVoicePlugin.h"

#import "RbRvc.h"
#import "rb_wsola.h"
#import "rb_ns.h"

#import <AVFoundation/AVFoundation.h>
#import <Flutter/Flutter.h>
#import <mach/mach.h>
#include <stdarg.h>
#include <unistd.h>

#define RB_FRAME_OUT 960 // 20ms @48k，Zego 自定义采集的标准帧长
#define RB_WORK_CHUNK 4800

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

/// 打内存占用，用来判断是不是被系统 jetsam 杀掉（iPhone XR 只有 3GB）
static void rb_log_footprint(NSString *tag) {
  struct task_vm_info vm;
  mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &cnt) == KERN_SUCCESS) {
    rb_flog(@"内存%@ footprint=%.0fMB（iPhone XR 可用上限约 1.4GB）",
            tag, (double)vm.phys_footprint / 1048576.0);
  }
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
  instance->_rvcQueue = dispatch_queue_create("rb_voice.rvc", DISPATCH_QUEUE_SERIAL);
  instance->_engineQueue = dispatch_queue_create("rb_voice.engine", DISPATCH_QUEUE_SERIAL);
  instance->_pcmQueue = dispatch_queue_create("rb_voice.pcm", DISPATCH_QUEUE_SERIAL);
  NSSetUncaughtExceptionHandler(&rb_uncaught_handler);
  rb_flog(@"=== 插件注册 pid=%d ===", (int)getpid());
  rb_log_footprint(@"启动");
  [registrar addMethodCallDelegate:instance channel:channel];
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  if ([call.method isEqualToString:@"log"]) {
    rb_flog(@"[Dart] %@", [call.arguments description]);
    result(nil);
  } else if ([call.method isEqualToString:@"logFootprint"]) {
    rb_log_footprint([call.arguments description] ?: @"手动");
    result(nil);
  } else if ([call.method isEqualToString:@"enable"]) {
    rb_flog(@"enable 调用 参数=%@", call.arguments);
    NSNumber *pitch = nil;
    NSString *voice = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      pitch = ((NSDictionary *)call.arguments)[@"pitch"];
      voice = ((NSDictionary *)call.arguments)[@"voice"];
    }
    _pitch = pitch ? pitch.doubleValue : 8.0;
    if ([voice isKindOfClass:[NSString class]]) _voice = [voice copy];
    // 起引擎绝不能占着主线程：VPIO 的 setVoiceProcessingEnabled 内部会走
    // AVFCapture 的全局设备注册锁，和 Zego 的音频/设备枚举撞上会主线程死锁，
    // 表现就是接听瞬间被系统 watchdog 杀掉（闪退）
    dispatch_async(_engineQueue, ^{
      BOOL ok = [self startEngine];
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
    // 切音色要编译/装载模型，放后台队列，别卡主线程
    dispatch_async(_rvcQueue, ^{
      [self switchVoice:voice];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@(self->_rvcReady ? 1 : 0));
      });
    });
  } else if ([call.method isEqualToString:@"rvcAvailable"]) {
    result(@(rb_rvc_platform_supported() ? 1 : 0));
  } else if ([call.method isEqualToString:@"voiceReady"]) {
    // 当前音色的端侧模型是否已装载成功（1=真的在跑 RVC，0=回退 WSOLA/原声）
    result(@(_rvcReady ? 1 : 0));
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
        result(@(self->_rvcReady ? 1 : 0));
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
  } else if ([call.method isEqualToString:@"prewarm"]) {
    // 进通话页先把麦克风引擎（含 VPIO）起好。
    // VPIO 初始化会走 AVFCapture 的全局设备锁，和 Zego 首次枚举设备撞上就是死锁；
    // 提前几秒起好，接听时只做轻量校正，彻底避开这条锁路径。
    // 预热时就要把当前预设的音调带进来：shifter 是按 _pitch 建的，
    // 这里不设就只能用默认 8.0，用户选了别的预设也听不出变化。
    NSNumber *prePitch = nil;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      prePitch = ((NSDictionary *)call.arguments)[@"pitch"];
    }
    if ([prePitch isKindOfClass:[NSNumber class]]) _pitch = prePitch.doubleValue;
    rb_flog(@"prewarm 音调=%.1f 半音", _pitch);
    dispatch_async(_engineQueue, ^{
      BOOL ok = [self startEngine];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(@(ok ? self->_sampleRate : 0));
      });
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
    if (v.length > 0 && _rvcReady && _rvc && [_voice isEqualToString:v]) return;
    // 先摘掉指针再销毁，音频线程/推理线程不会再摸到已释放的上下文
    rb_rvc *old = _rvc;
    _rvc = NULL;
    _rvcReady = NO;
    if (old) rb_rvc_destroy(old);
    _voice = [v copy];
    if (!rb_rvc_platform_supported()) {
      rb_flog(@"模型未就绪或系统不支持，回退 WSOLA");
      return;
    }
    if (_voice.length == 0) return;
    rb_flog(@"开始装载音色 %@", _voice);
    _rvc = rb_rvc_create([[self modelsDir] UTF8String], [_voice UTF8String]);
    _rvcReady = (_rvc && rb_rvc_is_ready(_rvc)) ? YES : NO;
    _rvcDropped = 0;
    _rvcMsTotal = 0;
    _rvcBlocks = 0;
    rb_log_footprint([NSString stringWithFormat:@"装载%@后", v]);
    rb_flog(@"音色 %@ 装载结果=%d", _voice, (int)_rvcReady);
  }
}

// ---------------- 引擎启停 ----------------

/// 只改音频会话，不创建/重建引擎。可反复调用，代价很低。
- (void)applySessionCategory {
  NSError *err = nil;
  AVAudioSession *session = [AVAudioSession sharedInstance];
  // 通话默认走听筒，不强制 DefaultToSpeaker：避免接通后被钉成扬声器外放，
  // 外放声音又被自身麦克风回收送回对方形成回声。
  [session setCategory:AVAudioSessionCategoryPlayAndRecord
                   mode:AVAudioSessionModeVoiceChat
                options:AVAudioSessionCategoryOptionAllowBluetooth
                  error:&err];
  [session setPreferredSampleRate:48000.0 error:nil];
  [session setPreferredIOBufferDuration:0.01 error:nil];
  [session setActive:YES error:&err];
  if (err) {
    rb_flog(@"音频会话设置告警: %@", err.localizedDescription);
  } else {
    rb_flog(@"音频会话已激活 category=PlayAndRecord mode=VoiceChat");
  }
}

- (BOOL)startEngine {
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

  rb_flog(@"startEngine 开始");
  rb_log_footprint(@"起引擎前");
  NSError *err = nil;
  [self applySessionCategory];

  _engine = [[AVAudioEngine alloc] init];
  if (!_engine) return NO;

  AVAudioInputNode *input = [_engine inputNode];

  // 系统级 VPIO：自带 AEC/AGC/NS。
  // 切到 Zego 自定义采集后，Zego 的 3A 不再作用于此链路，必须在这里补上。
  if (@available(iOS 13.0, *)) {
    NSError *vpErr = nil;
    rb_flog(@"开始启用 VPIO");
    if ([input setVoiceProcessingEnabled:YES error:&vpErr]) {
      rb_flog(@"VPIO 已启用（系统 AEC/AGC/NS）");
    } else if (vpErr) {
      rb_flog(@"VPIO 启用失败: %@", vpErr.localizedDescription);
    } else {
      rb_flog(@"VPIO 启用失败（无错误信息）");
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
  _in16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  _out16 = (int16_t *)calloc((size_t)_cap, sizeof(int16_t));
  _nsBuf = (float *)calloc((size_t)_cap, sizeof(float));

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
  rb_flog(@"引擎启动完成 rate=%d", _sampleRate);
  rb_log_footprint(@"起引擎后");
  return YES;
}

// ---------------- 采集回调 ----------------

- (void)handleBuffer:(AVAudioPCMBuffer *)buffer {
  int frames = (int)buffer.frameLength;
  if (frames <= 0) return;
  if (!buffer.floatChannelData) return;
  const float *src = buffer.floatChannelData[0];
  if (!_loggedFirstBuf) {
    _loggedFirstBuf = YES;
    BOOL viaRvc = (_rvcReady && _rvc);
    rb_flog(@"收到第一帧麦克风数据 frames=%d 路径=%@ 音色=%@ 降噪=%d/%d 音调=%.1f半音",
            frames, viaRvc ? @"RVC(延迟约2.3s)" : @"WSOLA(延迟约40ms)",
            _voice.length ? _voice : @"-", _nsOn, _nsLevel, _pitch);
    if (viaRvc) {
      // 通话里 2.3 秒延迟没法对话，提前喊一声，免得又被当成"卡顿"排查
      rb_flog(@"警告：当前走端侧 RVC，单句需凑满一片(2.32s)才出音，实时通话建议用音高预设(WSOLA)");
    }
    rb_log_footprint(@"首帧");
  }

  // 降噪在源头做：WSOLA 升调会把底噪一起抬上去，RVC 也一样
  const float *proc = src;
  if (_ns && _nsBuf) {
    rb_ns_process(_ns, src, _nsBuf, frames);
    proc = _nsBuf;
  }

  if (frames > _cap) {
    int newCap = frames * 2;
    int16_t *a = (int16_t *)realloc(_in16, (size_t)newCap * sizeof(int16_t));
    int16_t *b = (int16_t *)realloc(_out16, (size_t)newCap * sizeof(int16_t));
    float *c = (float *)realloc(_nsBuf, (size_t)newCap * sizeof(float));
    if (!a || !b || !c) return;
    _in16 = a;
    _out16 = b;
    _nsBuf = c;
    _cap = newCap;
  }

  if (_rvcReady && _rvc) {
    [self enqueueFloats:proc count:frames];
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
  int outFrames = rb_wsola_process(_shifter, _in16, frames, _out16);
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

- (void)drainRvc {
  int guard = 0;
  // RVC 一句需要 2.32 秒才凑满一片，之后还要把结果慢慢抽出来，
  // 所以循环上限比 WSOLA 大：一片最多吐出 57 个 100ms 块。
  while (guard++ < 600) {
    float in[RB_WORK_CHUNK];
    int n = 0;
    BOOL flushNow = NO;
    @synchronized(self) {
      if (!_running || !_rvcReady || !_rvc) {
        _busy = NO;
        return;
      }
      if (_pendN > 0) {
        n = _pendN < RB_WORK_CHUNK ? _pendN : RB_WORK_CHUNK;
        memcpy(in, _pend, (size_t)n * sizeof(float));
        memmove(_pend, _pend + n, (size_t)(_pendN - n) * sizeof(float));
        _pendN -= n;
        _lastInTime = CFAbsoluteTimeGetCurrent();
      } else if (rb_rvc_pending(_rvc) <= 0) {
        if (rb_rvc_partial(_rvc) > 0 &&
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
    // 与 switchVoice/stopEngine 的销毁互斥，避免音频线程用到已释放的 _rvc
    @synchronized(self) {
      if (_rvcReady && _rvc) {
        @try {
          if (flushNow) {
            rb_rvc_flush(_rvc);
            _rvcFlush++ ;
            outN = 0;
          } else {
            outN = rb_rvc_process(_rvc, n > 0 ? in : NULL, n, out, RB_WORK_CHUNK * 2);
          }
        } @catch (NSException *e) {
          NSLog(@"[RbRvc] 处理异常: %@", e.reason);
          outN = 0;
        }
      }
    }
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
  if (_rvc) {
    @synchronized(self) {
      rb_rvc *old = _rvc;
      _rvc = NULL;
      _rvcReady = NO;
      if (old) rb_rvc_destroy(old);
    }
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
  [self stopEngine];
}

@end
