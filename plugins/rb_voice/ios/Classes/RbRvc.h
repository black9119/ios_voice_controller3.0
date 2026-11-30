#ifndef rb_rvc_h
#define rb_rvc_h

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// RVC 端侧变声（CoreML）。仅在 iOS 16+ 且模型存在时可用，
/// iOS 12 上这些函数全部安全返回 0/NO，不会链接任何第三方库。
typedef struct rb_rvc rb_rvc;

/// 平台是否支持（iOS 16+）。iOS 12/13/15 一律返回 0。
int rb_rvc_platform_supported(void);

/// 当前是否已成功装载某个音色模型
int rb_rvc_is_ready(rb_rvc *ctx);

/// 创建上下文并尝试装载音色。voice 为空或模型缺失时返回上下文但 ready=0。
/// modelsDir 为音色模型所在目录（App Documents/rvc）。
rb_rvc *rb_rvc_create(const char *modelsDir, const char *voice);

/// 运行中切换音色（换生成器，HuBERT 共用）。成功返回 1。
int rb_rvc_set_voice(rb_rvc *ctx, const char *voice);

/// 输入：48kHz 单声道 float（AVAudioEngine 采集原始数据），frames 为样本数。
/// 输出：48kHz 单声道 float，写入 out（容量 outCap 个样本），返回写出样本数。
/// 内部做 48k→16k 重采样、120ms 分块（80ms hop）、CoreML 推理、40k→48k 重采样。
int rb_rvc_process(rb_rvc *ctx, const float *in48, int frames, float *out48, int outCap);

/// 还有多少样本在内部缓冲里等着输出（用于判断是否需要继续拉取）
int rb_rvc_pending(rb_rvc *ctx);

/// 清空缓冲，换通话时调用
void rb_rvc_reset(rb_rvc *ctx);

void rb_rvc_destroy(rb_rvc *ctx);

#ifdef __cplusplus
}
#endif

#endif
