#ifndef rb_llvc_h
#define rb_llvc_h

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// LLVC 端侧实时变声（ONNX Runtime，iOS 18）。
///
/// 接口刻意与 rb_rvc_* 保持同一语义，这样 RbVoicePlugin 的
/// 工作线程可以直接按指针二选一，不用写两套调度。
///
/// 与 RVC 的关键差别（也是换它的原因）：
///   - 模型 13MB / 3.26M 参数，RVC 是 230MB 级
///   - 一块 26ms（416 样本 @16k）就出音，端到端约 35ms
///     RVC 要凑满 2.32 秒才出音，通话里根本没法用
typedef struct rb_llvc rb_llvc;

/// 平台是否支持（本实现恒为 1，能否真跑取决于模型是否装载成功）
int rb_llvc_platform_supported(void);

/// 是否已成功装载（内部做过一次冒烟推理，失败则为 0，上层回退 WSOLA）
int rb_llvc_is_ready(rb_llvc *ctx);

/// 创建并装载。modelPath 为模型绝对路径（.onnx）。
/// 采样率由文件名判定：含 "_24k" 走 24k，否则 16k。两套签名只有样本数不同：
///
///   16k：input_chunk[416]  prev_front_ctx[32]  output[416]   （chunk 26ms，抽取/插值 3 倍）
///   24k：input_chunk[624]  prev_front_ctx[48]  output[624]   （chunk 26ms，抽取/插值 2 倍）
///
/// 其余四个状态张量两种采样率完全一致（帧数/感受野不随采样率变）：
///   enc_buf[1,512,510]  dec_buf[1,2,13,256]  out_buf[1,512,4]  convnet_pre_ctx[1,1,24]
rb_llvc *rb_llvc_create(const char *modelPath);

/// 输入 48k 单声道 float，输出 48k 单声道 float，返回写出样本数。
/// 内部：48k→16k 抽取 3 → 攒够 416 样本跑一块 → 16k→48k 插 3 → 环形缓冲。
/// 还没攒够一块时返回 0（这是机制决定的延迟，约 35ms）。
/// in48 传 NULL 且 frames<=0 时只排空环形缓冲。
int rb_llvc_process(rb_llvc *ctx, const float *in48, int frames, float *out48, int outCap);

/// 环形缓冲里还有多少 48k 样本可读
int rb_llvc_pending(rb_llvc *ctx);

/// 单块推理耗时统计（毫秒）。blocks=已跑块数，maxMs=历史峰值。
void rb_llvc_stats(rb_llvc *ctx, double *avgMs, double *maxMs, int *blocks);
void rb_llvc_reset_stats(rb_llvc *ctx);

/// 还没凑满一块的 16k 样本数（输入停止后上层据此触发 flush）
int rb_llvc_partial(rb_llvc *ctx);

/// 把残留不足一块的样本补零算掉。返回 1 表示产生了输出
int rb_llvc_flush(rb_llvc *ctx);

/// 换时钟域（48k↔16k、蓝牙 HFP 接通/断开）时调用：
/// 丢掉按旧采样率重采样出来的环形数据和重采样器历史，避免新格式下
/// 把旧数据当新数据放出来（听感是 80ms 的倍速/发飘）。
void rb_llvc_reset_ring(rb_llvc *ctx);

/// 清空所有缓冲与状态，换通话时调用
void rb_llvc_reset(rb_llvc *ctx);

void rb_llvc_destroy(rb_llvc *ctx);

/// 输出增益（默认 1.30：LLVC 训练目标本身比原声低约 2.4dB）
void rb_llvc_set_gain(rb_llvc *ctx, float gain);

/// 目标基频（Hz）：LLVC 本身保持输入 F0，七个音色槽位的音高层级靠这一级移调。
/// 0 = 关闭（真声级）。常见取值：青年男 175 / 中年男 145 / 老年男 118 /
/// 青年女 265 / 中年女 215 / 老年女 180。
void rb_llvc_set_target_hz(rb_llvc *ctx, float hz);

#ifdef __cplusplus
}
#endif

#endif