#import "RbLlvc.h"

#import <Foundation/Foundation.h>

#if __has_include(<onnxruntime_c_api.h>)
#import <onnxruntime_c_api.h>
#elif __has_include("onnxruntime_c_api.h")
#import "onnxruntime_c_api.h"
#else
#import <onnxruntime/onnxruntime_c_api.h>
#endif

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "rb_wsola.h"

/// 说明
/// ---------------------------------------------------------------
/// LLVC（Low-Latency Low-Resource Voice Conversion）端侧实时变声。
/// 模型在云电脑上用 PyTorch 导出为带显式状态的 ONNX：
///
///   in : input_chunk[416]       26ms @16k 的一块新音频
///        enc_buf    [1,512,510]  编码器缓存卷积状态
///        dec_buf    [1,2,13,256] 解码器卷积状态
///        out_buf    [1,512,4]    输出端缓存
///        convnet_pre_ctx [1,1,24] 前置卷积网状态
///        prev_front_ctx  [32]    上一块末尾 2L=32 样本，作为当前块的左上下文
///   out: output[416] + 五个 next_* 状态
///
/// 状态往返全在 C 侧做，会话只建一次。实测（云 CPU）单块 7.3ms，
/// RTF 0.28，端到端 35ms；模型 13MB。
/// ---------------------------------------------------------------

#define LL_CHUNK 416
#define LL_FRONT 32
#define LL_ENC_N (512 * 510)
#define LL_DEC_N (2 * 13 * 256)
#define LL_OUTB_N (512 * 4)
#define LL_CTX_N 24
#define LL_RING 96000 // 2 秒 @48k

#define RES_TAPS 96
#define RES_FC 0.16f // 7.68kHz / 48kHz：6.5k 以内平直，9k 以上压到 -66dB 以下

typedef struct rb_llvc {
  const OrtApi *ort;
  OrtEnv *env;
  OrtSession *sess;
  OrtSessionOptions *so;
  OrtMemoryInfo *mem;
  const char *inNames[6];
  const char *outNames[6];

  float *chunkIn;
  float *chunkOut;
  float *enc, *dec, *ob, *ctx, *front;
  float *nenc, *ndec, *nob, *nctx, *nfront;

  // 48k → 16k
  float dl[RES_TAPS];
  int dlw;
  int decPhase;
  // sr 域累积（按 chunk*4 动态分配）
  float *b16;
  int b16N;

  // ---- 输出后处理：1kHz 陷波 + 6.8k 四阶低通 ----
  // 实测所有 LLVC 模型输出在停顿段都有一条 1000Hz 窄带哨音（比底噪高 26~34dB），
  // 外加 4k 以上宽带沙声；真人录音没有。这里在 16k 域上滤掉，语音耗时 <1% CPU。
  double nz1, nz2;   // notch 状态 (DF2T)
  double l1z1, l1z2; // 低通第一级
  double l2z1, l2z2; // 低通第二级
  // ---- 音高后处理：LLVC 只换音色，不动基频；七个槽位靠这一级拉到各自目标基频 ----
  // 掩码式 VC 天生保持 F0（实测教师 115/145/176Hz 训出来，输出一律贴着输入走），
  // 所以年龄/性别的音高层级必须由外部移调来给，模型只管音色。
  rb_wsola *ps;
  int16_t *psIn;
  int16_t *psOut;
  float psTargetHz;  // 0 = 关闭移调
  float psSemis;     // 当前移调量（半音，带平滑）
  float psF0;        // 平滑后的输入基频
  float psCand;      // 待确认的移调量
  int psCandN;       // 连续一致窗数
  float psSemisApplied; // 已下发给移调器的值
  float psAcc[1024]; // 基频估计用的累积窗（16k/24k 都用 1024 点，够 4 个 80Hz 周期）
  int psAccN;
  int psTick;
  // 16k → 48k
  float dl2[RES_TAPS];
  int dl2w;
  // 输出环
  float *ring;
  int ringW;
  int ringR;
  float gain;
  int ready;

  // 采样率相关参数（16k / 24k 共用同一套代码，差别只有这四个数）
  int chunk;   // 一块的样本数：416@16k / 624@24k（都是 26ms）
  int frontN;  // 前视上下文 2L：32@16k / 48@24k
  int decim;   // 48k→sr 抽取比：3 / 2
  int interp;  // sr→48k 插值比：3 / 2
  float h[RES_TAPS]; // 该采样率下的抗混叠低通系数
  // 性能统计（给插件定期打日志用，判断 A12 到底跑不跑得赢实时）
  double costSum;
  double maxCost;
  int blocks;
} rb_llvc;

// ---------------- 重采样滤波器 ----------------

/// 按目标采样率现算 48k 域的抗混叠低通。
/// fc 是归一化截止（相对 48k）：16k 目标 → 0.16（7.68k），24k 目标 → 0.24（11.52k）。
/// 抽头数固定 96，24k 时相对过渡带更窄，实测 11k 以下平直、13k 以上 < -70dB。
static void res_build(float *h, double fc) {
  const int M = (RES_TAPS - 1) / 2;
  const double twopi = 6.283185307179586;
  double sum = 0.0;
  for (int k = 0; k < RES_TAPS; k++) {
    double x = (double)(k - M);
    double s;
    if (fabs(x) < 1e-9) {
      s = 2.0 * fc;
    } else {
      s = sin(twopi * fc * x) / (M_PI * x);
    }
    // Blackman 窗，压住阻带泄漏
    double w = 0.42 - 0.5 * cos(twopi * (double)k / (double)(RES_TAPS - 1)) +
               0.08 * cos(2.0 * twopi * (double)k / (double)(RES_TAPS - 1));
    h[k] = (float)(s * w);
    sum += h[k];
  }
  if (sum != 0.0) {
    for (int k = 0; k < RES_TAPS; k++) h[k] = (float)(h[k] / sum);
  }
}

/// 环形延迟线求卷积：dl 里 dlw 是下一个写入位置
static inline float res_dot(const float *h, const float *dl, int dlw) {
  float a = 0.0f;
  int idx = (dlw == 0) ? (RES_TAPS - 1) : (dlw - 1);
  for (int k = 0; k < RES_TAPS; k++) {
    a += h[k] * dl[idx];
    idx = (idx == 0) ? (RES_TAPS - 1) : (idx - 1);
  }
  return a;
}

// ---------------- 环形输出缓冲 ----------------

static void ring_push(rb_llvc *c, float v) {
  if (c->ringW - c->ringR >= LL_RING) c->ringR++; // 满了丢最旧，绝不无限涨
  c->ring[c->ringW % LL_RING] = v;
  c->ringW++;
}

// ---------------- 单块推理 ----------------

static int ll_run(rb_llvc *c) {
  OrtValue *in[6] = {NULL, NULL, NULL, NULL, NULL, NULL};
  OrtValue *out[6] = {NULL, NULL, NULL, NULL, NULL, NULL};
  int64_t dChunk[1] = {c->chunk};
  int64_t dFront[1] = {c->frontN};
  int64_t dEnc[3] = {1, 512, 510};
  int64_t dDec[4] = {1, 2, 13, 256};
  int64_t dOb[3] = {1, 512, 4};
  int64_t dCtx[3] = {1, 1, 24};
  OrtStatus *e = NULL;
  int ok = 0;

  e = c->ort->CreateTensorWithDataAsOrtValue(c->mem, c->chunkIn, c->chunk * sizeof(float), dChunk, 1,
                                             ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in[0]);
  if (!e) e = c->ort->CreateTensorWithDataAsOrtValue(c->mem, c->enc, LL_ENC_N * sizeof(float), dEnc, 3,
                                                     ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in[1]);
  if (!e) e = c->ort->CreateTensorWithDataAsOrtValue(c->mem, c->dec, LL_DEC_N * sizeof(float), dDec, 4,
                                                     ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in[2]);
  if (!e) e = c->ort->CreateTensorWithDataAsOrtValue(c->mem, c->ob, LL_OUTB_N * sizeof(float), dOb, 3,
                                                     ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in[3]);
  if (!e) e = c->ort->CreateTensorWithDataAsOrtValue(c->mem, c->ctx, LL_CTX_N * sizeof(float), dCtx, 3,
                                                     ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in[4]);
  if (!e) e = c->ort->CreateTensorWithDataAsOrtValue(c->mem, c->front, c->frontN * sizeof(float), dFront, 1,
                                                     ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in[5]);
  if (e) {
    c->ort->ReleaseStatus(e);
    goto done;
  }

  e = c->ort->Run(c->sess, NULL, (const char *const *)c->inNames, (const OrtValue *const *)in, 6,
                  (const char *const *)c->outNames, 6, out);
  if (e) {
    c->ort->ReleaseStatus(e);
    goto done;
  }

  {
    float *p = NULL;
    if (c->ort->GetTensorMutableData(out[0], (void **)&p) != NULL) goto done;
    memcpy(c->chunkOut, p, c->chunk * sizeof(float));
    if (c->ort->GetTensorMutableData(out[1], (void **)&p) != NULL) goto done;
    memcpy(c->nenc, p, LL_ENC_N * sizeof(float));
    if (c->ort->GetTensorMutableData(out[2], (void **)&p) != NULL) goto done;
    memcpy(c->ndec, p, LL_DEC_N * sizeof(float));
    if (c->ort->GetTensorMutableData(out[3], (void **)&p) != NULL) goto done;
    memcpy(c->nob, p, LL_OUTB_N * sizeof(float));
    if (c->ort->GetTensorMutableData(out[4], (void **)&p) != NULL) goto done;
    memcpy(c->nctx, p, LL_CTX_N * sizeof(float));
    if (c->ort->GetTensorMutableData(out[5], (void **)&p) != NULL) goto done;
    memcpy(c->nfront, p, c->frontN * sizeof(float));
  }

  memcpy(c->enc, c->nenc, LL_ENC_N * sizeof(float));
  memcpy(c->dec, c->ndec, LL_DEC_N * sizeof(float));
  memcpy(c->ob, c->nob, LL_OUTB_N * sizeof(float));
  memcpy(c->ctx, c->nctx, LL_CTX_N * sizeof(float));
  memcpy(c->front, c->nfront, c->frontN * sizeof(float));
  ok = 1;

done:
  for (int i = 0; i < 6; i++) {
    if (in[i]) c->ort->ReleaseValue(in[i]);
    if (out[i]) c->ort->ReleaseValue(out[i]);
  }
  return ok;
}

/// 二阶 IIR（直接 II 型转置），系数固定，单声道
static inline double biq(double x, double b0, double b1, double b2,
                         double a1, double a2, double *z1, double *z2) {
  double y = b0 * x + *z1;
  *z1 = b1 * x - a1 * y + *z2;
  *z2 = b2 * x - a2 * y;
  return y;
}

/// 1kHz 陷波（Q=30，去掉模型固有的窄带哨音）
static inline double rb_notch(rb_llvc *c, double x) {
  return biq(x, 0.99349748, -1.83574398, 0.99349748, -1.83574398, 0.98699496,
             &c->nz1, &c->nz2);
}

/// 6.8kHz 四阶低通（两级二阶，压掉宽带沙声）
static inline double rb_lpf(rb_llvc *c, double x) {
  x = biq(x, 0.53658853, 1.07317706, 0.53658853, 1.25544047, 0.40901378,
          &c->l1z1, &c->l1z2);
  return biq(x, 1.0, 2.0, 1.0, 1.51824184, 0.70396266, &c->l2z1, &c->l2z2);
}

/// 归一化自相关估基频。只用来算移调量，不进音频路径。
/// 三个坑都在真机上踩过：
///   1) 不滤高频时自相关会锁到 385Hz 的谐波簇，移调量直接打到 -9 半音封顶；
///   2) 停顿段/启动瞬态能量极低，估出来的值全是噪声；
///   3) 取全局最大相关会落在 2 倍周期上，低一个八度。
/// 所以：先两级一阶低通（约 450Hz）压掉谐波，再取「相关度达峰值 90% 的最小周期」，
/// 最后和上一帧比较，跳超过 6 个半音就判为不可信，保持上一次的移调量。
/// 返回 0 表示这一窗不可用。
static float rb_ps_est_f0(const float *x, int n, int sr, float prev) {
  int lo = sr / 420;              // 420Hz 上限
  int hi = sr / 65;               // 65Hz 下限
  if (hi >= n - 8) hi = n - 8;
  if (lo < 3 || hi <= lo + 2) return 0.0f;

  // 两级一阶低通，只做在副本上，音频路径不受影响
  static float y[1024];
  if (n > 1024) n = 1024;
  double a = exp(-2.0 * 3.14159265358979 * 450.0 / (double)sr);
  double y1 = 0.0, y2 = 0.0;
  for (int i = 0; i < n; i++) {
    y1 = (1.0 - a) * (double)x[i] + a * y1;
    y2 = (1.0 - a) * y1 + a * y2;
    y[i] = (float)y2;
  }

  double e0 = 0.0;
  for (int i = 0; i < n; i++) e0 += (double)y[i] * y[i];
  // 能量门：RMS < -60dBFS 的窗直接不用（首块瞬态、换气、停顿都落在这里）
  if (e0 / (double)n < 1e-6) return 0.0f;

  static float r[512];
  float rmax = 0.0f;
  int span = hi - lo + 1;
  if (span > 512) span = 512;
  for (int k = 0; k < span; k++) {
    int lag = lo + k;
    double acc = 0.0, e1 = 0.0;
    int m = n - lag;
    for (int i = 0; i < m; i++) {
      acc += (double)y[i] * y[i + lag];
      e1 += (double)y[i + lag] * y[i + lag];
    }
    float v = (e1 < 1e-9) ? 0.0f : (float)(acc / sqrt(e0 * e1));
    r[k] = v;
    if (v > rmax) rmax = v;
  }
  if (rmax < 0.55f) return 0.0f;
  float thr = 0.90f * rmax;
  float got = 0.0f;
  for (int k = 1; k + 1 < span; k++) {
    if (r[k] >= thr && r[k] >= r[k - 1] && r[k] >= r[k + 1]) {
      // 抛物线插值，把周期精度做到亚样本级（否则 1Hz 的量化误差会累积成跑调）
      double aa = r[k - 1], b = r[k], cc = r[k + 1];
      double den = aa - 2.0 * b + cc;
      double off = (fabs(den) > 1e-9) ? (0.5 * (aa - cc) / den) : 0.0;
      if (off > 1.0) off = 1.0;
      if (off < -1.0) off = -1.0;
      double lag = (double)(lo + k) + off;
      if (lag < 2.0) return 0.0f;
      got = (float)((double)sr / lag);
      break;
    }
  }
  if (got < 65.0f || got > 420.0f) return 0.0f;
  // 连续性：一帧跳超过 6 个半音基本是锁错周期（真语音高渐变远小于这个速度）
  if (prev > 0.0f) {
    float d = 12.0f * log2f(got / prev);
    if (d > 6.0f || d < -6.0f) return 0.0f;
  }
  return got;
}

/// 把一个 chunk 的样本过一遍移调器（没有目标基频时原样返回）
static void ps_apply(rb_llvc *c, const double *src, float *dst) {
  if (!c->ps || !c->psIn || !c->psOut || c->psTargetHz <= 0.0f) {
    for (int i = 0; i < c->chunk; i++) dst[i] = (float)src[i];
    return;
  }
  // 1) 累积 1024 点做基频估计（约每 4 块 = 104ms 更新一次，省 CPU）
  for (int i = 0; i < c->chunk && c->psAccN < 1024; i++) {
    c->psAcc[c->psAccN++] = (float)src[i];
  }
  if (c->psAccN >= 1024 || (c->psTick++ % 4) == 3) {
    int sr = (c->chunk == 624) ? 24000 : 16000;
    float f = rb_ps_est_f0(c->psAcc, c->psAccN, sr, c->psF0);
    if (f > 0.0f) {
      c->psF0 = (c->psF0 > 0.0f) ? (0.7f * c->psF0 + 0.3f * f) : f;
      float semis = 12.0f * log2f(c->psTargetHz / c->psF0);
      if (semis > 9.0f) semis = 9.0f;
      if (semis < -9.0f) semis = -9.0f;
      if (fabsf(semis) < 0.25f) semis = 0.0f;
      // 候选确认：连续两窗算出的移调量接近才生效。
      // 单窗突跳（首块瞬态、清音段锁错周期）不会把人声瞬间拽走。
      if (c->psCandN > 0 && fabsf(semis - c->psCand) < 1.0f) {
        c->psCandN++;
      } else {
        c->psCand = semis;
        c->psCandN = 1;
      }
      if (c->psCandN >= 2) {
        // 一阶平滑，避免换气造成台阶式跳变
        c->psSemis = (c->psSemis == 0.0f) ? semis : (0.75f * c->psSemis + 0.25f * semis);
        if (fabsf(c->psSemis - c->psSemisApplied) > 0.05f) {
          rb_wsola_set_pitch(c->ps, c->psSemis);
          c->psSemisApplied = c->psSemis;
        }
      }
    }
    c->psAccN = 0;
  }
  // 2) 转 int16 → WSOLA → 回 float
  for (int i = 0; i < c->chunk; i++) {
    double v = src[i];
    if (v > 1.0) v = 1.0;
    if (v < -1.0) v = -1.0;
    c->psIn[i] = (int16_t)lrint(v * 32767.0);
  }
  int got = rb_wsola_process(c->ps, c->psIn, c->chunk, c->psOut);
  if (got <= 0) {
    for (int i = 0; i < c->chunk; i++) dst[i] = (float)src[i];
    return;
  }
  for (int i = 0; i < c->chunk; i++) {
    dst[i] = (i < got) ? (float)((double)c->psOut[i] / 32767.0) : 0.0f;
  }
}

/// 把一块 sr 域结果升采样到 48k 并推进环形缓冲
static void emit_chunk(rb_llvc *c) {
  // 先在 16k/24k 域上做陷波 + 低通，再按目标基频移调，最后升采样。
  double tmp[1024];
  for (int i = 0; i < c->chunk; i++) {
    tmp[i] = rb_lpf(c, rb_notch(c, (double)c->chunkOut[i]));
  }
  float shifted[1024];
  ps_apply(c, tmp, shifted);
  for (int i = 0; i < c->chunk; i++) {
    double sm = (double)shifted[i];
    for (int j = 0; j < c->interp; j++) {
      c->dl2[c->dl2w] = (j == 0) ? (float)sm : 0.0f;
      c->dl2w = (c->dl2w + 1) % RES_TAPS;
      float v = res_dot(c->h, c->dl2, c->dl2w) * (float)c->interp * c->gain;
      // 软限幅：原来直接切在 0.98，响一点的音节就是硬削波，听着"劈、刺"，
      // 也是"像变声器"的元凶之一。这里过 0.80 之后走 tanh 拐点，圆着压下来。
      {
        const float knee = 0.90f, top = 0.99f;
        float av = fabsf(v);
        if (av > knee) {
          float over = (av - knee) / (top - knee);
          if (over > 1.0f) over = 1.0f;
          av = knee + (top - knee) * tanhf(over);
        }
        v = (v < 0.0f) ? -av : av;
      }
      ring_push(c, v);
    }
  }
}

// ---------------- 对外接口 ----------------

int rb_llvc_platform_supported(void) {
  // 和 RVC 保持同一条线：只在 iOS 18 及以上真正启用。
  // 真机证据：iPhone 7（iOS 12.5.7）在 rb_llvc_create 里直接闪退，
  // 日志停在「开始装载 LLVC 音色」这一行，进程随即重启（pid 变了）。
  // ONNX Runtime 1.30 的会话创建在 iOS 12 上不安全，别拿它赌。
  if (@available(iOS 18.0, *)) return 1;
  return 0;
}

int rb_llvc_is_ready(rb_llvc *ctx) { return ctx ? ctx->ready : 0; }

/// 目标基频（Hz）。0 = 关闭移调（真声级保持原样）。
/// 每个槽位给一个固定值，LLVC 只负责音色，音高层级由这里决定。
void rb_llvc_set_target_hz(rb_llvc *ctx, float hz) {
  if (!ctx) return;
  if (hz < 0.0f) hz = 0.0f;
  if (hz > 0.0f && hz < 70.0f) hz = 70.0f;
  if (hz > 400.0f) hz = 400.0f;
  ctx->psTargetHz = hz;
  ctx->psF0 = 0.0f;
  ctx->psSemis = 0.0f;
  ctx->psCand = 0.0f;
  ctx->psCandN = 0;
  ctx->psSemisApplied = 0.0f;
  ctx->psAccN = 0;
  ctx->psTick = 0;
  if (ctx->ps) {
    rb_wsola_reset(ctx->ps);
    rb_wsola_set_pitch(ctx->ps, 0.0f);
  }
}

void rb_llvc_set_gain(rb_llvc *ctx, float gain) {
  if (ctx && gain > 0.1f && gain < 4.0f) ctx->gain = gain;
}

rb_llvc *rb_llvc_create(const char *modelPath) {
  if (!rb_llvc_platform_supported()) return NULL;
  rb_llvc *c = (rb_llvc *)calloc(1, sizeof(rb_llvc));
  if (!c) return NULL;

  // 采样率由文件名决定：..._24k.onnx 走 24k，其余按 16k。
  // 两块模型的网络结构完全一致（enc 510 帧 / dec 13 帧 / out_buf 4 帧 /
  // convnet_pre_ctx 24），只有 chunk、front 和重采样比随采样率变。
  int is24 = 0;
  if (modelPath && strstr(modelPath, "_24k") != NULL) is24 = 1;
  c->chunk = is24 ? 624 : 416;
  c->frontN = is24 ? 48 : 32;
  c->decim = is24 ? 2 : 3;
  c->interp = is24 ? 2 : 3;
  res_build(c->h, 0.96 * 0.5 * (double)(is24 ? 24000 : 16000) / 48000.0);

  // 16k：流式输出比离线参考低 2.5dB，1.30 正好把电平补回来。
  // 24k：3000 步权重（SSB1050）在闸门里比 16k 现役响 3.3dB，按等响度折算 0.89。
  //      真机觉得偏小/偏炸，通话界面「微调」里的增益滑杆可现场调（0.6~2.4×），不用重编。
  c->gain = is24 ? 0.89f : 1.30f;
  c->ring = (float *)calloc(LL_RING, sizeof(float));
  c->chunkIn = (float *)calloc((size_t)c->chunk, sizeof(float));
  c->chunkOut = (float *)calloc((size_t)c->chunk, sizeof(float));
  c->b16 = (float *)calloc((size_t)c->chunk * 4, sizeof(float));
  c->psIn = (int16_t *)calloc((size_t)c->chunk, sizeof(int16_t));
  c->psOut = (int16_t *)calloc((size_t)c->chunk, sizeof(int16_t));
  c->ps = rb_wsola_create(is24 ? 24000 : 16000, 0.0f);
  c->psTargetHz = 0.0f;
  c->psSemis = 0.0f;
  c->psF0 = 0.0f;
  c->psCand = 0.0f;
  c->psCandN = 0;
  c->psSemisApplied = 0.0f;
  c->psAccN = 0;
  c->psTick = 0;
  c->enc = (float *)calloc(LL_ENC_N, sizeof(float));
  c->dec = (float *)calloc(LL_DEC_N, sizeof(float));
  c->ob = (float *)calloc(LL_OUTB_N, sizeof(float));
  c->ctx = (float *)calloc(LL_CTX_N, sizeof(float));
  c->front = (float *)calloc((size_t)c->frontN, sizeof(float));
  c->nenc = (float *)calloc(LL_ENC_N, sizeof(float));
  c->ndec = (float *)calloc(LL_DEC_N, sizeof(float));
  c->nob = (float *)calloc(LL_OUTB_N, sizeof(float));
  c->nctx = (float *)calloc(LL_CTX_N, sizeof(float));
  c->nfront = (float *)calloc((size_t)c->frontN, sizeof(float));
  if (!c->ring || !c->chunkIn || !c->chunkOut || !c->b16 || !c->enc || !c->dec || !c->ob || !c->ctx ||
      !c->front || !c->nenc || !c->ndec || !c->nob || !c->nctx || !c->nfront) {
    return c; // ready 仍为 0，上层回退 WSOLA
  }
  if (!modelPath) return c;

  c->inNames[0] = "input_chunk";
  c->inNames[1] = "enc_buf";
  c->inNames[2] = "dec_buf";
  c->inNames[3] = "out_buf";
  c->inNames[4] = "convnet_pre_ctx";
  c->inNames[5] = "prev_front_ctx";
  c->outNames[0] = "output";
  c->outNames[1] = "next_enc_buf";
  c->outNames[2] = "next_dec_buf";
  c->outNames[3] = "next_out_buf";
  c->outNames[4] = "next_convnet_pre_ctx";
  c->outNames[5] = "next_prev_front_ctx";

  c->ort = OrtGetApiBase()->GetApi(ORT_API_VERSION);
  if (!c->ort) return c;
  if (c->ort->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "rb_llvc", &c->env) != NULL) return c;
  if (c->ort->CreateSessionOptions(&c->so) != NULL) return c;
  c->ort->SetIntraOpNumThreads(c->so, 4);
  c->ort->SetSessionGraphOptimizationLevel(c->so, ORT_ENABLE_ALL);
  if (c->ort->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &c->mem) != NULL) return c;

  if (c->ort->CreateSession(c->env, [NSString stringWithUTF8String:modelPath].UTF8String, c->so,
                            &c->sess) != NULL) {
    return c;
  }

  // 冒烟推理一次：既校验模型签名对不对，也把 ORT 的图优化/内存池预热掉，
  // 免得第一块在音频线程上现编译卡一下（那就是一次可听的爆音）。
  if (ll_run(c)) {
    rb_llvc_reset(c);
    c->ready = 1;
  }
  return c;
}

int rb_llvc_pending(rb_llvc *ctx) { return ctx ? (ctx->ringW - ctx->ringR) : 0; }

int rb_llvc_partial(rb_llvc *ctx) { return ctx ? ctx->b16N : 0; }

int rb_llvc_flush(rb_llvc *ctx) {
  if (!ctx || !ctx->ready || ctx->b16N <= 0) return 0;
  if (ctx->b16N < ctx->chunk)
    memset(ctx->b16 + ctx->b16N, 0, (size_t)(ctx->chunk - ctx->b16N) * sizeof(float));
  memcpy(ctx->chunkIn, ctx->b16, (size_t)ctx->chunk * sizeof(float));
  ctx->b16N = 0;
  if (!ll_run(ctx)) return 0;
  emit_chunk(ctx);
  return 1;
}

void rb_llvc_reset(rb_llvc *ctx) {
  if (!ctx) return;
  ctx->b16N = 0;
  ctx->dlw = 0;
  ctx->decPhase = 0;
  ctx->dl2w = 0;
  ctx->nz1 = ctx->nz2 = 0.0;
  ctx->l1z1 = ctx->l1z2 = 0.0;
  ctx->l2z1 = ctx->l2z2 = 0.0;
  ctx->ringW = 0;
  ctx->ringR = 0;
  ctx->psAccN = 0;
  ctx->psTick = 0;
  ctx->psF0 = 0.0f;
  ctx->psSemis = 0.0f;
  ctx->psCand = 0.0f;
  ctx->psCandN = 0;
  ctx->psSemisApplied = 0.0f;
  if (ctx->ps) {
    rb_wsola_reset(ctx->ps);
    rb_wsola_set_pitch(ctx->ps, 0.0f);
  }
  memset(ctx->dl, 0, sizeof(ctx->dl));
  memset(ctx->dl2, 0, sizeof(ctx->dl2));
  memset(ctx->b16, 0, (size_t)ctx->chunk * 4 * sizeof(float));
  if (ctx->enc) memset(ctx->enc, 0, (size_t)LL_ENC_N * sizeof(float));
  if (ctx->dec) memset(ctx->dec, 0, (size_t)LL_DEC_N * sizeof(float));
  if (ctx->ob) memset(ctx->ob, 0, (size_t)LL_OUTB_N * sizeof(float));
  if (ctx->ctx) memset(ctx->ctx, 0, (size_t)LL_CTX_N * sizeof(float));
  if (ctx->front) memset(ctx->front, 0, (size_t)ctx->frontN * sizeof(float));
}

int rb_llvc_process(rb_llvc *ctx, const float *in48, int frames, float *out48, int outCap) {
  if (!ctx || !ctx->ready) return 0;
  if (frames > 0 && !in48) return 0;
  // out48 为空 / outCap<=0 = 只喂不取，用来预灌缓冲深度
  if (frames <= 0 && (!out48 || outCap <= 0)) return 0;

  if (frames > 0) {
    for (int i = 0; i < frames; i++) {
      // 48k → 16k：先过低通延迟线，每 3 个取 1 个
      ctx->dl[ctx->dlw] = in48[i];
      ctx->dlw = (ctx->dlw + 1) % RES_TAPS;
      if (++ctx->decPhase >= ctx->decim) {
        ctx->decPhase = 0;
        float s = res_dot(ctx->h, ctx->dl, ctx->dlw);
        ctx->b16[ctx->b16N++] = s;
        if (ctx->b16N >= ctx->chunk) {
          memcpy(ctx->chunkIn, ctx->b16, (size_t)ctx->chunk * sizeof(float));
          int keep = ctx->b16N - ctx->chunk;
          if (keep > 0) memmove(ctx->b16, ctx->b16 + ctx->chunk, (size_t)keep * sizeof(float));
          ctx->b16N = keep;
          CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
          if (ll_run(ctx)) emit_chunk(ctx);
          double ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
          ctx->costSum += ms;
          if (ms > ctx->maxCost) ctx->maxCost = ms;
          ctx->blocks++;
        }
      }
    }
  }

  if (!out48 || outCap <= 0) return 0; // 只喂不取

  int avail = ctx->ringW - ctx->ringR;
  int m = avail < outCap ? avail : outCap;
  for (int i = 0; i < m; i++) {
    out48[i] = ctx->ring[ctx->ringR % LL_RING];
    ctx->ringR++;
  }
  if (ctx->ringW == ctx->ringR) {
    ctx->ringW = 0;
    ctx->ringR = 0;
  }
  return m;
}

void rb_llvc_reset_ring(rb_llvc *ctx) {
  if (!ctx) return;
  ctx->ringW = 0;
  ctx->ringR = 0;
  // 重采样器的历史滤波器状态和未凑满的 16k 余量一起清掉：
  // 新旧采样率下这些数据的"时间轴"不一样，留着就是错位。
  memset(ctx->dl, 0, sizeof(ctx->dl));
  memset(ctx->dl2, 0, sizeof(ctx->dl2));
  memset(ctx->b16, 0, (size_t)ctx->chunk * 4 * sizeof(float));
  ctx->dlw = 0;
  ctx->dl2w = 0;
  ctx->decPhase = 0;
  ctx->b16N = 0;
  // 移调器内部也有 80ms 级缓冲，时钟域一变必须一起丢掉，否则会把旧格式的
  // 尾巴按新格式放出来（听感是半秒的走音）。
  ctx->psAccN = 0;
  ctx->psTick = 0;
  ctx->psCand = 0.0f;
  ctx->psCandN = 0;
  ctx->psSemisApplied = 0.0f;
  if (ctx->ps) rb_wsola_reset(ctx->ps);
}

void rb_llvc_stats(rb_llvc *ctx, double *avgMs, double *maxMs, int *blocks) {
  if (!ctx) return;
  if (blocks) *blocks = ctx->blocks;
  if (maxMs) *maxMs = ctx->maxCost;
  if (avgMs) *avgMs = ctx->blocks > 0 ? ctx->costSum / (double)ctx->blocks : 0.0;
}

void rb_llvc_reset_stats(rb_llvc *ctx) {
  if (!ctx) return;
  ctx->costSum = 0.0;
  ctx->maxCost = 0.0;
  ctx->blocks = 0;
}

void rb_llvc_destroy(rb_llvc *ctx) {
  if (!ctx) return;
  if (ctx->ort) {
    if (ctx->sess) ctx->ort->ReleaseSession(ctx->sess);
    if (ctx->mem) ctx->ort->ReleaseMemoryInfo(ctx->mem);
    if (ctx->so) ctx->ort->ReleaseSessionOptions(ctx->so);
    if (ctx->env) ctx->ort->ReleaseEnv(ctx->env);
  }
  if (ctx->ps) rb_wsola_destroy(ctx->ps);
  free(ctx->psIn);
  free(ctx->psOut);
  free(ctx->ring);
  free(ctx->chunkIn);
  free(ctx->chunkOut);
  free(ctx->b16);
  free(ctx->enc);
  free(ctx->dec);
  free(ctx->ob);
  free(ctx->ctx);
  free(ctx->front);
  free(ctx->nenc);
  free(ctx->ndec);
  free(ctx->nob);
  free(ctx->nctx);
  free(ctx->nfront);
  free(ctx);
}