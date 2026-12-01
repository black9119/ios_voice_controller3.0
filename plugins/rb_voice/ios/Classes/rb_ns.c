// 降噪：100Hz 高通 + 20ms 帧级噪声门（自适应地板）
//
// 为什么按帧而不是按样本：逐样本包络的动态范围太大，白噪的瞬时低谷会被当成
// “安静”，门就永远开着；按 20ms 帧算 RMS 后，噪声帧和语音帧分得很开。
//
// 1) 2 阶巴特沃斯高通 100Hz：房间低频轰鸣、直流
// 2) 每 20ms 算一帧 RMS
// 3) 噪声地板 = 最近 8s（400 帧）里最安静的那一帧，再用 0.4×慢峰值兜底，
//    这样人声再连续也抬不动地板
// 4) 门限 = 地板 × 倍率（level 0/1/2 → 1.5/2.2/3.2），软拐点 + 帧内线性斜坡，
//    30ms 帧率下不会出现“抽气”，也不会有台阶噪声
// 5) 输出比输入晚一帧（20ms），对通话链路无所谓

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#include "rb_ns.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define NS_HIST 400   // 8s / 20ms

struct rb_ns {
    int fs;
    int on;
    int level;

    // 高通（Direct Form I）
    double hp_b0, hp_b1, hp_b2, hp_a1, hp_a2;
    double hp_x1, hp_x2, hp_y1, hp_y2;

    int frameLen;
    int accN;
    double sumSq;
    float *acc;

    float *outBuf;      // 正在吐出的那一帧（已算好增益）
    int outPos;
    int outValid;
    double gFrom, gTo;

    double *hist;       // 帧 RMS 环形缓冲
    int histIdx;
    int histFill;
    double nf;
    double peak;

    double gPrev;
    double thrK;
    double gMin;
};

static void hp_design(rb_ns *c, double fc) {
    double w0 = 2.0 * M_PI * fc / (double)c->fs;
    double cw = cos(w0), sw = sin(w0);
    double alpha = sw / (2.0 * 0.7071067811865476);
    double a0 = 1.0 + alpha;
    c->hp_b0 = ((1.0 + cw) * 0.5) / a0;
    c->hp_b1 = (-(1.0 + cw)) / a0;
    c->hp_b2 = c->hp_b0;
    c->hp_a1 = (-2.0 * cw) / a0;
    c->hp_a2 = (1.0 - alpha) / a0;
    c->hp_x1 = c->hp_x2 = c->hp_y1 = c->hp_y2 = 0.0;
}

static void apply_level(rb_ns *c) {
    if (c->level <= 0) {
        c->thrK = 1.5;
        c->gMin = 0.50;
    } else if (c->level == 1) {
        c->thrK = 2.2;
        c->gMin = 0.20;
    } else {
        c->thrK = 3.2;
        c->gMin = 0.10;
    }
}

rb_ns *rb_ns_create(int sample_rate) {
    rb_ns *c = (rb_ns *)calloc(1, sizeof(rb_ns));
    if (!c) return NULL;
    c->fs = sample_rate > 0 ? sample_rate : 48000;
    c->on = 1;
    c->level = 1;
    c->frameLen = c->fs / 50;
    if (c->frameLen < 64) c->frameLen = 64;

    c->acc = (float *)calloc((size_t)c->frameLen, sizeof(float));
    c->outBuf = (float *)calloc((size_t)c->frameLen, sizeof(float));
    c->hist = (double *)calloc(NS_HIST, sizeof(double));
    if (!c->acc || !c->outBuf || !c->hist) {
        rb_ns_destroy(c);
        return NULL;
    }

    hp_design(c, 100.0);
    c->accN = 0;
    c->sumSq = 0.0;
    c->outPos = 0;
    c->outValid = 0;
    c->gFrom = 1.0;
    c->gTo = 1.0;
    c->gPrev = 1.0;
    c->histIdx = 0;
    c->histFill = 0;
    c->nf = 1e-5;
    c->peak = 1e-3;
    apply_level(c);
    return c;
}

void rb_ns_set_enabled(rb_ns *c, int on) {
    if (!c) return;
    c->on = on ? 1 : 0;
    if (c->on) {
        c->accN = 0;
        c->sumSq = 0.0;
        c->outPos = 0;
        c->outValid = 0;
        c->gPrev = 1.0;
        c->histFill = 0;
        c->nf = 1e-5;
        c->peak = 1e-3;
    }
}

void rb_ns_set_level(rb_ns *c, int level) {
    if (!c) return;
    if (level < 0) level = 0;
    if (level > 2) level = 2;
    c->level = level;
    apply_level(c);
}

void rb_ns_reset(rb_ns *c) {
    if (!c) return;
    c->hp_x1 = c->hp_x2 = c->hp_y1 = c->hp_y2 = 0.0;
    c->accN = 0;
    c->sumSq = 0.0;
    c->outPos = 0;
    c->outValid = 0;
    c->gFrom = c->gTo = c->gPrev = 1.0;
    c->histIdx = 0;
    c->histFill = 0;
    c->nf = 1e-5;
    c->peak = 1e-3;
}

// 每完成一帧：估地板、算增益、把这一帧挂到输出
static void close_frame(rb_ns *c) {
    double rms = sqrt(c->sumSq / (double)c->frameLen);
    c->sumSq = 0.0;
    c->accN = 0;

    // 噪声地板：最近 8s 最安静的一帧
    c->hist[c->histIdx] = rms;
    if (++c->histIdx >= NS_HIST) c->histIdx = 0;
    if (c->histFill < NS_HIST) c->histFill++;
    double mn = 1e9;
    for (int i = 0; i < c->histFill; i++) {
        if (c->hist[i] < mn) mn = c->hist[i];
    }
    c->nf = mn;

    // 慢峰值兜底：人声持续时地板不许爬到语音电平
    if (rms > c->peak) c->peak = rms;
    else c->peak *= 0.997;
    if (c->peak < 1e-4) c->peak = 1e-4;
    if (c->nf > c->peak * 0.4) c->nf = c->peak * 0.4;
    if (c->nf < 1e-7) c->nf = 1e-7;

    double thr = c->nf * c->thrK;
    double lin = (rms - thr) / (thr + 1e-9);
    if (lin < 0.0) lin = 0.0;
    if (lin > 1.0) lin = 1.0;
    double target = c->gMin + (1.0 - c->gMin) * lin;

    if (!c->on) target = 1.0;

    c->gFrom = c->gPrev;
    c->gTo = target;
    c->gPrev = target;

    // 这一帧作为输出内容（原样，增益在吐出时按斜坡乘）
    memcpy(c->outBuf, c->acc, (size_t)c->frameLen * sizeof(float));
    c->outPos = 0;
    c->outValid = 1;
}

int rb_ns_process(rb_ns *c, const float *in, float *out, int frames) {
    if (!c || !in || !out || frames <= 0) return 0;

    for (int i = 0; i < frames; i++) {
        // 1) 高通
        double x = (double)in[i];
        double y = c->hp_b0 * x + c->hp_b1 * c->hp_x1 + c->hp_b2 * c->hp_x2
                 - c->hp_a1 * c->hp_y1 - c->hp_a2 * c->hp_y2;
        c->hp_x2 = c->hp_x1;
        c->hp_x1 = x;
        c->hp_y2 = c->hp_y1;
        c->hp_y1 = y;

        // 2) 当前要吐的一帧（比输入晚一帧）
        double g = 1.0, v = 0.0;
        if (c->outValid) {
            v = (double)c->outBuf[c->outPos];
            double t = (double)(c->outPos + 1) / (double)c->frameLen;
            g = c->gFrom + (c->gTo - c->gFrom) * t;
            if (g < 0.0) g = 0.0;
            if (g > 1.0) g = 1.0;
            c->outPos++;
            if (c->outPos >= c->frameLen) {
                c->outPos = 0;
                c->outValid = 0;
            }
        }
        double vv = v * g;
        if (vv > 0.999) vv = 0.999;
        if (vv < -0.999) vv = -0.999;
        out[i] = (float)vv;

        // 3) 攒帧
        c->acc[c->accN++] = (float)y;
        c->sumSq += y * y;
        if (c->accN >= c->frameLen) close_frame(c);
    }
    return frames;
}

void rb_ns_destroy(rb_ns *c) {
    if (!c) return;
    free(c->acc);
    free(c->outBuf);
    free(c->hist);
    free(c);
}
