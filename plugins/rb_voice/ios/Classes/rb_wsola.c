// WSOLA 变声（时域重叠相加 + 相似度对齐 + 变速重采样）
//
// 思路和 SoundTouch 一类成熟实现是同一路：
//   1) 以 p = 2^(半音/12) 的比例对信号做“时长伸缩”（音高不变、时长拉长 p 倍）
//   2) 再把拉长后的信号按 p 倍速重采样读回来（音高 ×p、时长复原）
// 重采样会把共振峰一起搬移，所以男声抬 8 个半音后不再只是“捏着嗓子”，
// 声道特征也跟着变化 —— 这就是纯 pitch 参数做不到男女区分的原因。
//
// v2.1（对齐 Win 端调音台）：三处修复
//   a) 相似度搜索窗 ±64 → ±512：64 个样本连 125Hz 的一个周期（384 样本）都盖不住，
//      拼接口相位对不上，每 256 样本一次不连续 → 187Hz 嗡嗡“机器嗓”
//   b) 升调前加 4 阶巴特沃斯抗混叠低通：直接抽取会把高频折叠成金属味杂音
//   c) 读指针线性插值 → Catmull-Rom 三次插值：高频失真变小

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#include "rb_wsola.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define GRAIN   512
#define HOP     256
#define OV      (GRAIN - HOP)
#define SMAX    512           // 相似度搜索半径（原 64，48k 下只有 1.3ms）
#define SSTEP   2             // 粗搜步长，命中后再 ±1 精搜
#define IN_CAP  4096          // v2.3：8192→4096，48k 下 85ms 余量足够，少搬一半字节
#define ST_CAP  4096
#define OLA_CAP (GRAIN + HOP + 64)
#define PRE_ROLL (SMAX + 64)  // 压缩时保留的前置样本，保证搜索负半轴有货

typedef struct {
    double b0, b1, b2, a1, a2;
    double x1, x2, y1, y2;
} rb_bq;

struct rb_wsola {
    int fs;
    double p;
    double ha;

    float *inBuf;
    int inLen;
    double analysisPos;
    double prevPos;

    float *ola;
    int grainIdx;
    int outAbs;

    float *stBuf;
    int stLen;
    double stRead;

    float *tmpl;
    float tmplEx;         // 模板能量，随 tmpl 一起更新，省掉每个 hop 重算一次
    float hann[GRAIN];
    int primed;

    int lpOn;
    double lpFc;
    rb_bq lp1;
    rb_bq lp2;
};

// ---------------- 双二阶（Direct Form I）----------------

static void bq_lowpass(rb_bq *f, double fc, double fs, double q) {
    double w0 = 2.0 * M_PI * fc / fs;
    double cw = cos(w0), sw = sin(w0);
    double alpha = sw / (2.0 * q);
    double a0 = 1.0 + alpha;
    f->b0 = ((1.0 - cw) * 0.5) / a0;
    f->b1 = (1.0 - cw) / a0;
    f->b2 = f->b0;
    f->a1 = (-2.0 * cw) / a0;
    f->a2 = (1.0 - alpha) / a0;
    f->x1 = f->x2 = f->y1 = f->y2 = 0.0;
}

static double bq_run(rb_bq *f, double x) {
    double y = f->b0 * x + f->b1 * f->x1 + f->b2 * f->x2
             - f->a1 * f->y1 - f->a2 * f->y2;
    f->x2 = f->x1;
    f->x1 = x;
    f->y2 = f->y1;
    f->y1 = y;
    return y;
}

static void compact_in(rb_wsola *c) {
    int shift = (int)c->prevPos - PRE_ROLL;
    if (shift <= 0) return;
    if ((int)c->analysisPos < shift) shift = (int)c->analysisPos;
    if (shift <= 0) return;
    if (shift > c->inLen) shift = c->inLen;
    memmove(c->inBuf, c->inBuf + shift, (size_t)(c->inLen - shift) * sizeof(float));
    c->inLen -= shift;
    c->analysisPos -= shift;
    c->prevPos -= shift;
}

static void compact_st(rb_wsola *c) {
    if (c->stRead < 2048.0) return;
    int shift = (int)c->stRead - 256;
    if (shift <= 0) return;
    // 读指针一旦越过可读长度（启动阶段没货却仍在读），旧逻辑直接 return，
    // 于是 stLen 卡在 ST_CAP、stRead 无限增长，之后每个样本都判“没数据”，
    // 整条链路输出纯静音。这里把越界的读指针拉回来。
    if (shift > c->stLen) shift = c->stLen;
    if (shift <= 0) { c->stRead = 0.0; return; }
    memmove(c->stBuf, c->stBuf + shift, (size_t)(c->stLen - shift) * sizeof(float));
    c->stLen -= shift;
    c->stRead -= (double)shift;
    if (c->stRead < 0.0) c->stRead = 0.0;
}

static void emit_to_st(rb_wsola *c) {
    if (c->stLen + HOP > ST_CAP) compact_st(c);
    if (c->stLen + HOP > ST_CAP) return;
    for (int i = 0; i < HOP; i++) c->stBuf[c->stLen + i] = c->ola[i];
    c->stLen += HOP;
}

// 在 [nominal - SMAX, nominal + SMAX] 里找与模板最相似的起点：
// 先用步长 2 粗搜，再在最好点 ±1 精搜（比逐点搜省一半算力，精度不丢）
//
// v2.3：原来全部走 double，A15/A16 上只能用 2 lane 的 NEON 甚至退化到标量。
// 改成 float + 4 路手写展开，让编译器直接生成 vfma 四通道；精度对“找最相似”
// 完全够（相关系数只用来排序），实测这条路径的耗时能压掉一半以上。
static float corr_at(rb_wsola *c, int base, float ex) {
    if (base < 0 || base + GRAIN > c->inLen) return -1e30f;
    const float *a = c->inBuf + base;
    const float *t = c->tmpl;

    float acc0 = 0.f, acc1 = 0.f, acc2 = 0.f, acc3 = 0.f;
    float ea0 = 0.f, ea1 = 0.f, ea2 = 0.f, ea3 = 0.f;
    int i = 0;
    for (; i + 4 <= OV; i += 4) {
        float v0 = a[i], v1 = a[i + 1], v2 = a[i + 2], v3 = a[i + 3];
        acc0 += v0 * t[i];
        acc1 += v1 * t[i + 1];
        acc2 += v2 * t[i + 2];
        acc3 += v3 * t[i + 3];
        ea0 += v0 * v0;
        ea1 += v1 * v1;
        ea2 += v2 * v2;
        ea3 += v3 * v3;
    }
    for (; i < OV; i++) {
        float v = a[i];
        acc0 += v * t[i];
        ea0 += v * v;
    }
    float acc = (acc0 + acc1) + (acc2 + acc3);
    float ea = (ea0 + ea1) + (ea2 + ea3);
    if (ea < 1e-9f) return -1e30f;
    return acc / sqrtf(ea * ex);
}

static int gen_hop(rb_wsola *c) {
    double nominal = c->analysisPos;
    if ((int)(nominal + GRAIN + SMAX) + 4 > c->inLen) return 0;

    int bestD = 0;
    if (c->primed) {
        // 模板能量在 tmpl 更新时就算好了，这里直接取
        float ex = c->tmplEx;
        if (ex < 1e-9f) ex = 1e-9f;

        int coarse = 0;
        double best = -1e30;
        for (int d = -SMAX; d <= SMAX; d += SSTEP) {
            float sc = corr_at(c, (int)nominal + d, ex);
            if (sc > best) { best = sc; coarse = d; }
        }
        if (best < -1e29) {
            bestD = 0;
        } else {
            bestD = coarse;
            for (int d = coarse - 1; d <= coarse + 1; d += 2) {
                if (d == coarse) continue;
                float sc = corr_at(c, (int)nominal + d, ex);
                if (sc > best) { best = sc; bestD = d; }
            }
        }
    } else {
        bestD = 0;
    }

    int gs = (int)nominal + bestD;
    if (gs < 0) gs = 0;
    if (gs + GRAIN > c->inLen) gs = c->inLen - GRAIN;
    if (gs < 0) return 0;

    int rel = c->grainIdx * HOP - c->outAbs;
    if (rel < 0 || rel + GRAIN > OLA_CAP) return 0;

    for (int i = 0; i < GRAIN; i++) {
        c->ola[rel + i] += c->inBuf[gs + i] * c->hann[i];
    }

    c->prevPos = (double)gs;
    if (gs + HOP + OV <= c->inLen) {
        for (int i = 0; i < OV; i++) c->tmpl[i] = c->inBuf[gs + HOP + i];
        float e = 0.f;
        for (int i = 0; i < OV; i++) e += c->tmpl[i] * c->tmpl[i];
        c->tmplEx = e;
    }
    c->primed = 1;

    c->grainIdx++;
    c->analysisPos += c->ha;

    if (c->grainIdx >= 2) {
        emit_to_st(c);
        memmove(c->ola, c->ola + HOP, (size_t)GRAIN * sizeof(float));
        memset(c->ola + GRAIN, 0, (size_t)(OLA_CAP - GRAIN) * sizeof(float));
        c->outAbs += HOP;
    }
    return 1;
}

rb_wsola *rb_wsola_create(int sample_rate, float semis) {
    rb_wsola *c = (rb_wsola *)calloc(1, sizeof(rb_wsola));
    if (!c) return NULL;
    c->inBuf = (float *)calloc(IN_CAP, sizeof(float));
    c->ola = (float *)calloc(OLA_CAP, sizeof(float));
    c->stBuf = (float *)calloc(ST_CAP, sizeof(float));
    c->tmpl = (float *)calloc(OV, sizeof(float));
    if (!c->inBuf || !c->ola || !c->stBuf || !c->tmpl) {
        rb_wsola_destroy(c);
        return NULL;
    }
    for (int i = 0; i < GRAIN; i++) {
        c->hann[i] = 0.5f - 0.5f * (float)cos(2.0 * M_PI * (double)i / (double)GRAIN);
    }
    c->fs = sample_rate > 0 ? sample_rate : 48000;
    rb_wsola_set_pitch(c, semis);
    return c;
}

void rb_wsola_set_pitch(rb_wsola *c, float semis) {
    if (!c) return;
    if (semis < -12.0f) semis = -12.0f;
    if (semis > 12.0f) semis = 12.0f;
    double p = pow(2.0, (double)semis / 12.0);
    if (p < 0.5) p = 0.5;
    if (p > 2.0) p = 2.0;
    c->p = p;
    c->ha = (double)HOP / p;

    // 只有升调（抽取读取）才需要抗混叠；截止放在 0.4*fs/p，
    // 留出一段过渡带，避免把有用的高频一起削掉
    if (p > 1.02) {
        double fc = 0.40 * (double)c->fs / p;
        double cap = 0.42 * (double)c->fs;
        if (fc > cap) fc = cap;
        if (fc < 300.0) fc = 300.0;
        c->lpOn = 1;
        c->lpFc = fc;
        // 两节 RBJ 低通级联 = 4 阶巴特沃斯
        bq_lowpass(&c->lp1, fc, (double)c->fs, 0.541196100146197);
        bq_lowpass(&c->lp2, fc, (double)c->fs, 1.306562964876377);
    } else {
        c->lpOn = 0;
    }
}

void rb_wsola_reset(rb_wsola *c) {
    if (!c) return;
    memset(c->inBuf, 0, (size_t)IN_CAP * sizeof(float));
    memset(c->ola, 0, (size_t)OLA_CAP * sizeof(float));
    memset(c->stBuf, 0, (size_t)ST_CAP * sizeof(float));
    memset(c->tmpl, 0, (size_t)OV * sizeof(float));
    c->tmplEx = 0.f;
    c->inLen = 0;
    c->analysisPos = 0.0;
    c->prevPos = 0.0;
    c->grainIdx = 0;
    c->outAbs = 0;
    c->stLen = 0;
    c->stRead = 0.0;
    c->primed = 0;
    c->lp1.x1 = c->lp1.x2 = c->lp1.y1 = c->lp1.y2 = 0.0;
    c->lp2.x1 = c->lp2.x2 = c->lp2.y1 = c->lp2.y2 = 0.0;
}

int rb_wsola_process(rb_wsola *c, const int16_t *in, int frames, int16_t *out) {
    if (!c || !out) return 0;

    if (frames > 0 && in) {
        if (c->inLen + frames > IN_CAP) compact_in(c);
        int room = IN_CAP - c->inLen;
        int n = frames < room ? frames : room;
        if (c->lpOn) {
            for (int i = 0; i < n; i++) {
                double x = (double)in[i] * (1.0 / 32768.0);
                x = bq_run(&c->lp1, x);
                x = bq_run(&c->lp2, x);
                c->inBuf[c->inLen + i] = (float)x;
            }
        } else {
            for (int i = 0; i < n; i++) {
                c->inBuf[c->inLen + i] = (float)in[i] * (1.0f / 32768.0f);
            }
        }
        c->inLen += n;
    }

    for (int n = 0; n < frames; n++) {
        int guard = 0;
        while ((double)(c->stLen - 2) - c->stRead < 1.0 && guard++ < 16) {
            if (!gen_hop(c)) break;
        }
        double pos = c->stRead;
        if (pos + 2.0 >= (double)c->stLen) {
            // 启动阶段缓冲还没填满：补静音，但读指针不能前进，
            // 否则读指针会跑到写入进度前面，之后永远追不回来。
            out[n] = 0;
            continue;
        }
        int idx = (int)pos;
        double t = pos - (double)idx;
        double p0 = idx > 0 ? (double)c->stBuf[idx - 1] : (double)c->stBuf[idx];
        double p1 = (double)c->stBuf[idx];
        double p2 = (double)c->stBuf[idx + 1];
        double p3 = (double)c->stBuf[idx + 2];
        // Catmull-Rom
        double v = 0.5 * ((2.0 * p1)
                          + (-p0 + p2) * t
                          + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t * t
                          + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t * t * t);
        if (v > 0.999) v = 0.999;
        if (v < -0.999) v = -0.999;
        out[n] = (int16_t)(v * 32767.0);
        c->stRead += c->p;
    }

    compact_st(c);
    return frames;
}

void rb_wsola_destroy(rb_wsola *c) {
    if (!c) return;
    free(c->inBuf);
    free(c->ola);
    free(c->stBuf);
    free(c->tmpl);
    free(c);
}
