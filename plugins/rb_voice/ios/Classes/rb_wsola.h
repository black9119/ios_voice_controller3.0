#ifndef rb_wsola_h
#define rb_wsola_h

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct rb_wsola rb_wsola;

/// 创建上下文。semis 为音调半音数（0 = 原声，+8 ≈ 男声变女声）
rb_wsola *rb_wsola_create(int sample_rate, float semis);

/// 实时改音调（-12 ~ 12）
void rb_wsola_set_pitch(rb_wsola *ctx, float semis);

/// 清空内部缓冲（换通话时用）
void rb_wsola_reset(rb_wsola *ctx);

/// 处理一帧：in 为 16bit 单声道 PCM，frames 为样本数；
/// out 需能容纳 frames 个样本，返回实际写出的样本数（正常等于 frames）
int rb_wsola_process(rb_wsola *ctx, const int16_t *in, int frames, int16_t *out);

void rb_wsola_destroy(rb_wsola *ctx);

#ifdef __cplusplus
}
#endif

#endif
