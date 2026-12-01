#ifndef rb_ns_h
#define rb_ns_h

/// 轻量降噪：100Hz 高通 + 自适应噪声门（软拐点扩展器）
///
/// 目标不是“洗干净”，而是把麦克风底噪、房间沙沙声在没人说话时压下去，
/// 说话时保持原声不动，不引入金属感。对升调后一起被抬起来的底噪尤其有效。
///
/// level：0 轻 / 1 标准 / 2 强（默认 1）

typedef struct rb_ns rb_ns;

#ifdef __cplusplus
extern "C" {
#endif

rb_ns *rb_ns_create(int sample_rate);
void rb_ns_set_enabled(rb_ns *c, int on);
void rb_ns_set_level(rb_ns *c, int level);
void rb_ns_reset(rb_ns *c);

/// in/out 可以是同一块内存（原地处理），单声道 float，frames 为样本数
int rb_ns_process(rb_ns *c, const float *in, float *out, int frames);

void rb_ns_destroy(rb_ns *c);

#ifdef __cplusplus
}
#endif

#endif
