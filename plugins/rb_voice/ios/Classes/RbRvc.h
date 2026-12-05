#ifndef rb_rvc_h
#define rb_rvc_h

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// RVC 端侧变声（ONNX Runtime，iOS 18）。模型缺失时安全返回 0/NO，
/// 上层可回退到 WSOLA。
typedef struct rb_rvc rb_rvc;

/// 平台是否支持（本实现恒为 1，能否真正变声取决于模型是否装载成功）
int rb_rvc_platform_supported(void);

/// 当前是否已成功装载某个音色模型
int rb_rvc_is_ready(rb_rvc *ctx);

/// 创建上下文并尝试装载音色。
/// modelsDir 为模型目录（App Documents/rvc），需要其中的：
///   hub.onnx、<voice>_gen.onnx（没有该名称时找 <voice>.onnx）
rb_rvc *rb_rvc_create(const char *modelsDir, const char *voice);

/// 运行中切换音色。当前实现由上层重建上下文（返回 0）。
int rb_rvc_set_voice(rb_rvc *ctx, const char *voice);

/// 输入：48kHz 单声道 float（AVAudioEngine 采集原始数据）。
/// 输出：48kHz 单声道 float，写入 out（容量 outCap 个样本），返回写出样本数。
/// 内部：48k→16k、累积满 T 帧（2.32s）→ hub → 生成器 → 48k。
/// 未凑满一片时返回 0，输出因此滞后一片，这是机制决定的延迟。
int rb_rvc_process(rb_rvc *ctx, const float *in48, int frames, float *out48, int outCap);

/// 还有多少 48k 样本可读（上层据此继续拉取）
int rb_rvc_pending(rb_rvc *ctx);

/// 还没凑满一片的 16k 样本数。输入停止超过约 120ms 时上层据此触发 flush
int rb_rvc_partial(rb_rvc *ctx);

/// 把残留不足一片的样本补零算掉，否则短句（<2.32s）不会出音。返回 1 表示产生了输出
int rb_rvc_flush(rb_rvc *ctx);

/// 清空缓冲，换通话时调用
void rb_rvc_reset(rb_rvc *ctx);

void rb_rvc_destroy(rb_rvc *ctx);

#ifdef __cplusplus
}
#endif

#endif