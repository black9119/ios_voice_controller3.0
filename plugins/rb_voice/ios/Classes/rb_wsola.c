// WSOLA 变声（时域重叠相加 + 相似度对齐 + 变速重采样）
//
// 思路和 SoundTouch 一类成熟实现是同一路：
//   1) 以 p = 2^(半音/12) 的比例对信号做“时长伸缩”（音高不变、时长拉长 p 倍）
//   2) 再把拉长后的信号按 p 倍速重采样读回来（音高 ×p、时长复原）
// 重采样会把共振峰一起搬移，所以男声抬 8 个半音后不再只是“捏着嗓子”，
// 声道特征也跟着变化 —— 这就是纯 pitch 参数做不到男女区分的原因。

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#include "rb_wsola.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define GRAIN  512
#define HOP    256
#define OV     (GRAIN - HOP)
#define SMAX   64
#define IN_CAP 8192
#define ST_CAP 8192
#define OLA_CAP (GRAIN + HOP + 64)

struct rb_wsola {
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
    float hann[GRAIN];
    int primed;
};

static void compact_in(rb_wsola *c) {
    int shift = (int)c->prevPos - 128;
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
    if (shift <= 0 || shift >= c->stLen) return;
    memmove(c->stBuf, c->stBuf + shift, (size_t)(c->stLen - shift) * sizeof(float));
    c->stLen -= shift;
    c->stRead -= shift;
}

static void emit_to_st(rb_wsola *c) {
    if (c->stLen + HOP > ST_CAP) compact_st(c);
    if (c->stLen + HOP > ST_CAP) return;
    for (int i = 0; i < HOP; i++) c->stBuf[c->stLen + i] = c->ola[i];
    c->stLen += HOP;
}

static int gen_hop(rb_wsola *c) {
    double nominal = c->analysisPos;
    if ((int)(nominal + GRAIN + SMAX) + 2 > c->inLen) return 0;

    int bestD = 0;
    if (c->primed) {
        double ex = 0.0;
        for (int i = 0; i < OV; i++) {
            double t = (double)c->tmpl[i];
            ex += t * t;
        }
        if (ex < 1e-9) ex = 1e-9;
        double best = -1e30;
        for (int d = -SMAX; d <= SMAX; d++) {
            int s = (int)nominal + d;
            if (s < 0 || s + GRAIN > c->inLen) continue;
            double acc = 0.0, ea = 0.0;
            for (int i = 0; i < OV; i++) {
                double a = (double)c->inBuf[s + i];
                acc += a * (double)c->tmpl[i];
                ea += a * a;
            }
            if (ea < 1e-9) continue;
            double score = acc / sqrt(ea * ex);
            if (score > best) { best = score; bestD = d; }
        }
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
    (void)sample_rate;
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
}

void rb_wsola_reset(rb_wsola *c) {
    if (!c) return;
    memset(c->inBuf, 0, (size_t)IN_CAP * sizeof(float));
    memset(c->ola, 0, (size_t)OLA_CAP * sizeof(float));
    memset(c->stBuf, 0, (size_t)ST_CAP * sizeof(float));
    memset(c->tmpl, 0, (size_t)OV * sizeof(float));
    c->inLen = 0;
    c->analysisPos = 0.0;
    c->prevPos = 0.0;
    c->grainIdx = 0;
    c->outAbs = 0;
    c->stLen = 0;
    c->stRead = 0.0;
    c->primed = 0;
}

int rb_wsola_process(rb_wsola *c, const int16_t *in, int frames, int16_t *out) {
    if (!c || !out) return 0;

    if (frames > 0 && in) {
        if (c->inLen + frames > IN_CAP) compact_in(c);
        int room = IN_CAP - c->inLen;
        int n = frames < room ? frames : room;
        for (int i = 0; i < n; i++) {
            c->inBuf[c->inLen + i] = (float)in[i] * (1.0f / 32768.0f);
        }
        c->inLen += n;
    }

    for (int n = 0; n < frames; n++) {
        int guard = 0;
        while ((double)(c->stLen - 1) - c->stRead < 1.0 && guard++ < 12) {
            if (!gen_hop(c)) break;
        }
        double pos = c->stRead;
        if (pos + 1.0 >= (double)c->stLen) {
            out[n] = 0;
            c->stRead += c->p;
            continue;
        }
        int idx = (int)pos;
        double f = pos - (double)idx;
        double v = (double)c->stBuf[idx] * (1.0 - f) + (double)c->stBuf[idx + 1] * f;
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
