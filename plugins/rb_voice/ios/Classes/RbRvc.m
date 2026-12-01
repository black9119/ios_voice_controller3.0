#import "RbRvc.h"

#import <CoreML/CoreML.h>
#import <Foundation/Foundation.h>
#include <math.h>

/// 说明
/// ---------------------------------------------------------------
/// 端侧 RVC 变声的宿主。只依赖系统框架（CoreML + Foundation），
/// 不链接任何第三方库，所以 iOS 12 上能正常安装、正常启动，
/// 只是 rb_rvc_platform_supported() 返回 0，走不到这里。
///
/// 模型约定（tools/export_voice.py 导出，单个融合模型）：
///   输入 audio_in  : Float32 [1, 1920]   16kHz / 120ms
///   输入 f0        : Float32 [1, 12]     基频 Hz（本文件用自相关算，100fps）
///   输入 semitones : Float32 [1]         额外变调半角（0 为不调）
///   输出 audio_out : Float32 [1, 1, 4800] 40kHz / 120ms
/// 采样率换算与基频估计全部在本文件内完成（48k→16k 抽取、40k→48k 线性插值）。
/// ---------------------------------------------------------------

#define RB_RVC_SR_IN 16000
#define RB_RVC_SR_OUT 40000
#define RB_RVC_SR_HW 48000
#define RB_RVC_CHUNK_IN 1920 // 120ms @16k
#define RB_RVC_HOP_IN 1280   // 80ms -> 40ms 重叠
#define RB_RVC_CHUNK_OUT 4800
#define RB_RVC_HOP_OUT 3840
#define RB_RVC_RING 96000 // 2s @48k，够抖动用
#define RB_RVC_OUT48 5760 // 120ms @48k（= 4800@40k × 1.2）
#define RB_RVC_OVL48 1920 // 40ms @48k 交叉淡化重叠
#define RB_RVC_HOP48 3840 // 80ms @48k 每块推进量

struct rb_rvc {
  __unsafe_unretained MLModel *model;
  char *voiceName;

  // 48k 输入累积
  float *inBuf;
  int inFrames;
  int inCap;

  // 16k 累积（用于按 hop 取窗）
  float *b16;
  int b16Frames;
  int b16Cap;

  // 40k→48k 之后的输出环形缓冲
  float *ring;
  int ringW;
  int ringR;

  // 上一次块的尾窗（40ms @48k），用于重叠交叉淡化
  float *tail;
  int tailLen;

  // 推理/重采样用的堆缓冲（音频线程栈很紧，不放栈上）
  float *out40;
  float *up48;
  float prevLast; // 40k 上一块最后一个样本，插值时补末尾

  int ready;
};

// ---------------- 平台判断 ----------------

int rb_rvc_platform_supported(void) {
  if (@available(iOS 16.0, *)) {
    return 1;
  }
  return 0;
}

// ---------------- 模型装载 ----------------

static MLModel *rb_load_model(NSString *path) {
  NSURL *url = [NSURL fileURLWithPath:path];
  if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
    return nil;
  }
  NSError *err = nil;
  MLModel *m = nil;
  if ([path hasSuffix:@".mlmodelc"]) {
    MLModelConfiguration *cfg = [[MLModelConfiguration alloc] init];
    cfg.computeUnits = MLComputeUnitsAll;
    m = [MLModel modelWithContentsOfURL:url configuration:cfg error:&err];
  } else {
    // .mlpackage / .mlmodel：先编译成 mlmodelc 再装载
    NSURL *compiled = [MLModel compileModelAtURL:url error:&err];
    if (compiled) {
      MLModelConfiguration *cfg = [[MLModelConfiguration alloc] init];
      cfg.computeUnits = MLComputeUnitsAll;
      m = [MLModel modelWithContentsOfURL:compiled configuration:cfg error:&err];
    }
  }
  if (err) {
    NSLog(@"[RbRvc] 模型装载失败 %@: %@", path, err.localizedDescription);
  }
  return m;
}

static int rb_rvc_load_voice(rb_rvc *ctx, const char *voice, const char *modelsDir) {
  if (!ctx || !voice || !voice[0] || !modelsDir) return 0;
  NSString *dir = [NSString stringWithUTF8String:modelsDir];
  NSString *name = [NSString stringWithUTF8String:voice];
  NSString *base = [dir stringByAppendingPathComponent:name];
  NSString *c = [base stringByAppendingPathExtension:@"mlmodelc"];
  NSString *p = [base stringByAppendingPathExtension:@"mlpackage"];
  NSString *s = [base stringByAppendingPathExtension:@"mlmodel"];

  MLModel *m = nil;
  if ([[NSFileManager defaultManager] fileExistsAtPath:c]) {
    m = rb_load_model(c);
  } else if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
    m = rb_load_model(p);
  } else if ([[NSFileManager defaultManager] fileExistsAtPath:s]) {
    m = rb_load_model(s);
  }
  if (!m) {
    ctx->ready = 0;
    return 0;
  }
  ctx->model = m;
  free(ctx->voiceName);
  ctx->voiceName = strdup(voice);
  ctx->ready = 1;
  NSLog(@"[RbRvc] 音色已装载: %@", name);
  return 1;
}

// ---------------- 缓冲区工具 ----------------

static int rb_ensure_cap(float **buf, int *cap, int need) {
  if (*cap >= need) return 1;
  int n = need * 2;
  float *p = (float *)realloc(*buf, (size_t)n * sizeof(float));
  if (!p) return 0;
  *buf = p;
  *cap = n;
  return 1;
}

static int rb_ring_free(rb_rvc *c) { return RB_RVC_RING - (c->ringW - c->ringR); }

static void rb_ring_push(rb_rvc *c, const float *src, int n) {
  for (int i = 0; i < n; i++) {
    c->ring[c->ringW % RB_RVC_RING] = src[i];
    c->ringW++;
  }
  if (c->ringW - c->ringR > RB_RVC_RING) {
    c->ringR = c->ringW - RB_RVC_RING;
  }
}

// ---------------- 基频估计（16k，20ms 窗 / 10ms 步进，归一化自相关） ----------------

#define RB_F0_FRAMES 12
#define RB_F0_WIN 320
#define RB_F0_HOP 160
#define RB_F0_LAG_MIN 32  // 500Hz
#define RB_F0_LAG_MAX 320 // 50Hz

static void rb_f0_16k(const float *x, int total, float *f0) {
  for (int t = 0; t < RB_F0_FRAMES; t++) {
    const float *f = x + t * RB_F0_HOP;
    if ((t * RB_F0_HOP) + RB_F0_WIN > total) {
      f0[t] = 0.0f;
      continue;
    }
    // 去直流
    float mean = 0.0f;
    for (int i = 0; i < RB_F0_WIN; i++) mean += f[i];
    mean /= (float)RB_F0_WIN;
    // 能量门限（静音判无声）
    float energy = 0.0f;
    for (int i = 0; i < RB_F0_WIN; i++) {
      float v = f[i] - mean;
      energy += v * v;
    }
    if (energy / RB_F0_WIN < 1e-5f) {
      f0[t] = 0.0f;
      continue;
    }
    float best = 0.0f;
    int bestLag = 0;
    for (int lag = RB_F0_LAG_MIN; lag <= RB_F0_LAG_MAX; lag++) {
      float s = 0.0f, e1 = 0.0f, e2 = 0.0f;
      for (int i = 0; i + lag < RB_F0_WIN; i++) {
        float a = f[i] - mean;
        float b = f[i + lag] - mean;
        s += a * b;
        e1 += a * a;
        e2 += b * b;
      }
      float r = s / (sqrtf(e1 * e2) + 1e-9f);
      if (r > best) {
        best = r;
        bestLag = lag;
      }
    }
    f0[t] = (bestLag && best > 0.3f) ? (float)RB_RVC_SR_IN / (float)bestLag : 0.0f;
  }
}

// ---------------- CoreML 推理 ----------------

static int rb_predict(rb_rvc *c, const float *in16, float *out40) {
  if (!c->ready || !c->model) return 0;

  NSError *err = nil;
  MLMultiArray *audio = [[MLMultiArray alloc] initWithShape:@[ @1, @(RB_RVC_CHUNK_IN) ]
                                                   dataType:MLMultiArrayDataTypeFloat32
                                                      error:&err];
  if (!audio) return 0;
  memcpy(audio.dataPointer, in16, RB_RVC_CHUNK_IN * sizeof(float));

  // 基频：12 帧，与模型输出帧数一致
  float f0buf[RB_F0_FRAMES];
  rb_f0_16k(in16, RB_RVC_CHUNK_IN, f0buf);
  MLMultiArray *f0arr = [[MLMultiArray alloc] initWithShape:@[ @1, @(RB_F0_FRAMES) ]
                                                   dataType:MLMultiArrayDataTypeFloat32
                                                      error:&err];
  if (!f0arr) return 0;
  memcpy(f0arr.dataPointer, f0buf, RB_F0_FRAMES * sizeof(float));

  MLMultiArray *semi = [[MLMultiArray alloc] initWithShape:@[ @1 ]
                                                  dataType:MLMultiArrayDataTypeFloat32
                                                     error:&err];
  if (!semi) return 0;
  ((float *)semi.dataPointer)[0] = 0.0f;

  NSDictionary<NSString *, id> *inputs =
      @{@"audio_in" : audio, @"f0" : f0arr, @"semitones" : semi};

  id<MLFeatureProvider> out = nil;
  @try {
    out = [c->model predictionFromFeatures:[[MLDictionaryFeatureProvider alloc]
                                               initWithDictionary:inputs
                                                             error:&err]
                                     error:&err];
  } @catch (NSException *e) {
    NSLog(@"[RbRvc] 推理异常: %@", e.reason);
    return 0;
  }
  if (!out || err) {
    NSLog(@"[RbRvc] 推理失败: %@", err.localizedDescription);
    return 0;
  }

  MLFeatureValue *fv = [out featureValueForName:@"audio_out"];
  MLMultiArray *y = fv.multiArrayValue;
  if (!y) return 0;
  memcpy(out40, y.dataPointer, RB_RVC_CHUNK_OUT * sizeof(float));
  return 1;
}

// ---------------- 重采样 ----------------

// 48k -> 16k：3 点盒式平均后抽取，抑制高频折叠
static int rb_down48to16(const float *in, int n48, float *out16, int cap16) {
  int n16 = n48 / 3;
  if (n16 > cap16) n16 = cap16;
  for (int i = 0; i < n16; i++) {
    out16[i] = (in[i * 3] + in[i * 3 + 1] + in[i * 3 + 2]) / 3.0f;
  }
  return n16;
}

// 40k -> 48k：线性插值，1.2 倍上采样（4800 -> 5760），末尾样本用上一块尾值补
static int rb_up40to48(rb_rvc *c, const float *in40, int n40, float *out48) {
  int n48 = (int)(((long long)n40 * RB_RVC_SR_HW) / RB_RVC_SR_OUT);
  for (int i = 0; i < n48; i++) {
    float t = (float)i * (float)RB_RVC_SR_OUT / (float)RB_RVC_SR_HW;
    int idx = (int)t;
    if (idx >= n40) idx = n40 - 1;
    float frac = t - (float)idx;
    float a = in40[idx];
    float b = (idx + 1 < n40) ? in40[idx + 1] : c->prevLast;
    out48[i] = a + (b - a) * frac;
  }
  if (n40 > 0) c->prevLast = in40[n40 - 1];
  return n48;
}

// ---------------- 对外接口 ----------------

rb_rvc *rb_rvc_create(const char *modelsDir, const char *voice) {
  rb_rvc *c = (rb_rvc *)calloc(1, sizeof(rb_rvc));
  if (!c) return NULL;
  c->inCap = 48000;
  c->inBuf = (float *)calloc((size_t)c->inCap, sizeof(float));
  c->b16Cap = 16000;
  c->b16 = (float *)calloc((size_t)c->b16Cap, sizeof(float));
  c->ring = (float *)calloc(RB_RVC_RING, sizeof(float));
  c->tailLen = RB_RVC_OVL48;
  c->tail = (float *)calloc((size_t)c->tailLen, sizeof(float));
  c->out40 = (float *)calloc(RB_RVC_CHUNK_OUT, sizeof(float));
  c->up48 = (float *)calloc(RB_RVC_OUT48, sizeof(float));
  c->prevLast = 0.0f;
  c->ringR = 0;
  c->ringW = 0;
  if (!rb_rvc_platform_supported()) {
    c->ready = 0;
    return c;
  }
  rb_rvc_load_voice(c, voice, modelsDir);
  return c;
}

int rb_rvc_is_ready(rb_rvc *ctx) { return ctx ? ctx->ready : 0; }

int rb_rvc_set_voice(rb_rvc *ctx, const char *voice) {
  if (!ctx) return 0;
  if (!rb_rvc_platform_supported()) return 0;
  // modelsDir 未保存，切换音色由上层重新 create 更安全
  return 0;
}

int rb_rvc_pending(rb_rvc *ctx) { return ctx ? (ctx->ringW - ctx->ringR) : 0; }

void rb_rvc_reset(rb_rvc *ctx) {
  if (!ctx) return;
  ctx->inFrames = 0;
  ctx->b16Frames = 0;
  ctx->ringR = 0;
  ctx->ringW = 0;
  if (ctx->tail) memset(ctx->tail, 0, (size_t)ctx->tailLen * sizeof(float));
}

int rb_rvc_process(rb_rvc *ctx, const float *in48, int frames, float *out48, int outCap) {
  if (!ctx || !ctx->ready) return 0;

  // 1) 累积 48k 输入
  if (!rb_ensure_cap(&ctx->inBuf, &ctx->inCap, ctx->inFrames + frames)) return 0;
  memcpy(ctx->inBuf + ctx->inFrames, in48, (size_t)frames * sizeof(float));
  ctx->inFrames += frames;

  // 2) 48k -> 16k
  int n16 = ctx->inFrames / 3;
  if (n16 > 0) {
    if (!rb_ensure_cap(&ctx->b16, &ctx->b16Cap, ctx->b16Frames + n16)) return 0;
    rb_down48to16(ctx->inBuf, n16 * 3, ctx->b16 + ctx->b16Frames, ctx->b16Cap - ctx->b16Frames);
    ctx->b16Frames += n16;
    int consumed = n16 * 3;
    memmove(ctx->inBuf, ctx->inBuf + consumed,
            (size_t)(ctx->inFrames - consumed) * sizeof(float));
    ctx->inFrames -= consumed;
  }

  // 3) 按 120ms 窗口 + 80ms 步进推理
  while (ctx->b16Frames >= RB_RVC_CHUNK_IN) {
    if (!rb_predict(ctx, ctx->b16, ctx->out40)) {
      ctx->b16Frames = 0; // 推理失败，丢弃避免堆积
      break;
    }
    int n48 = rb_up40to48(ctx, ctx->out40, RB_RVC_CHUNK_OUT, ctx->up48);
    if (n48 < RB_RVC_OVL48 + RB_RVC_HOP48) {
      ctx->b16Frames = 0;
      break;
    }

    // 前 40ms 与上一块尾窗交叉淡化，之后 80ms 是新内容
    for (int i = 0; i < RB_RVC_OVL48; i++) {
      float t = (float)i / (float)RB_RVC_OVL48;
      ctx->up48[i] = ctx->tail[i] * (1.0f - t) + ctx->up48[i] * t;
    }
    rb_ring_push(ctx, ctx->up48 + RB_RVC_OVL48, RB_RVC_HOP48);

    // 更新尾窗：本块最后 40ms
    for (int i = 0; i < RB_RVC_OVL48; i++) {
      ctx->tail[i] = ctx->up48[n48 - RB_RVC_OVL48 + i];
    }

    memmove(ctx->b16, ctx->b16 + RB_RVC_HOP_IN,
            (size_t)(ctx->b16Frames - RB_RVC_HOP_IN) * sizeof(float));
    ctx->b16Frames -= RB_RVC_HOP_IN;
  }

  // 4) 填充输出
  int avail = ctx->ringW - ctx->ringR;
  int n = avail < outCap ? avail : outCap;
  for (int i = 0; i < n; i++) {
    out48[i] = ctx->ring[ctx->ringR % RB_RVC_RING];
    ctx->ringR++;
  }
  if (ctx->ringW == ctx->ringR) {
    ctx->ringW = 0;
    ctx->ringR = 0;
  }
  return n;
}

void rb_rvc_destroy(rb_rvc *ctx) {
  if (!ctx) return;
  free(ctx->inBuf);
  free(ctx->b16);
  free(ctx->ring);
  free(ctx->tail);
  free(ctx->out40);
  free(ctx->up48);
  free(ctx->voiceName);
  free(ctx);
}
