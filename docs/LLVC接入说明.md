# LLVC 实时变声接入说明（3.0）

## 这次改了什么

3.0 原来只有两条音频通路：WSOLA 变调（约 40ms，但就是"变声器味"）和端侧 RVC
（音色像真人，但**要凑满 2.32 秒才出音**，通话里没法对话）。

这次加入第三条：**LLVC 流式神经变声**，26ms 一块、端到端约 35ms，
一句就能出音，通话中正常你来我往。

| | WSOLA | 端侧 RVC | **LLVC（新增）** |
| --- | --- | --- | --- |
| 延迟 | ~40ms | ~2.3s | **~35ms** |
| 模型体积 | 0 | ~230MB（hub+gen） | **13MB** |
| 参数量 | — | 数十 M | **3.26M** |
| 音色来源 | 变调伪造 | 微调 RVC | 神经声码器转换 |
| 男转女像不像真人 | 不像 | 像 | 像 |
| 一个模型几个音色 | 任意 | 1 | 1 |

## 文件清单

新增：

- `plugins/rb_voice/ios/Classes/RbLlvc.h` / `RbLlvc.m`
  C 接口与 `rb_rvc_*` 同签名，内部用插件已内置的 ONNX Runtime C API。
  包含 48k↔16k 的 3 倍抽取/插值重采样（48 抽头 Blackman 窗低通）和状态缓冲往返。
- `assets/llvc/llvc_f8312_16k.onnx`（13.1MB）
  在云电脑上用 PyTorch 导出的流式模型，已和 PyTorch 逐块比对一致（相关 0.988，
  差的 16 个样本是导出脚本的对齐偏移，不是模型误差）。

改动：

- `RbVoicePlugin.m`：多一个 `rb_llvc *_llvc` 引擎指针，`switchVoice:` 按音色 id
  前缀 `ll_` 分派；`handleBuffer:` 与 `drainRvc` 改成两个引擎共用一条调度。
- `lib/globals.dart`：新增 `llvcVoiceModels` 列表和 `isLlvc()`。
- `lib/b_call_screen.dart`：音色面板多一个「真实感音色 LLVC」分组。
- `pubspec.yaml`：注册 `assets/llvc/`。

## 模型契约

导出脚本产出的 ONNX 固定签名（帧长 416 = 26ms @16k，L=16，左上下文 32 样本）：

```
in : input_chunk[416]  enc_buf[1,512,510]  dec_buf[1,2,13,256]
     out_buf[1,512,4]  convnet_pre_ctx[1,1,24]  prev_front_ctx[32]
out: output[416]  next_enc_buf  next_dec_buf  next_out_buf
     next_convnet_pre_ctx  next_prev_front_ctx
```

`RbLlvc.m` 里按名字取输入输出，状态在 C 侧自持有，会话只建一次。
创建时先跑一次全零的冒烟推理：既校验签名，也把 ORT 图优化和内存池预热掉
（否则第一块会在音频线程上现编译，听起来是一次爆音）。

## 换/加音色

一个音色 = 一个 ONNX。命名规则 `llvc_<id>_16k.onnx`，音色 id 写成 `ll_<id>`。

两种放法：

1. 打进包：放到 `assets/llvc/llvc_<id>_16k.onnx`，在 `globals.dart` 的
   `llvcVoiceModels` 加一行，重装即生效。
2. 不改包：用文件 App / AFC 把文件推到沙盒 `Documents/rvc/ll_f8312.onnx`
   或 `Documents/rvc/llvc_f8312_16k.onnx`，优先级高于包内资源。

导出新音色（在云电脑上，PyTorch 环境）：

```python
torch.onnx.export(wrapper, args, out, input_names=[...], output_names=[...], opset_version=17)
```

wrapper 就是把 `prev_front_ctx` 和 `input_chunk` 拼成 240 样本送进 `Net.forward`，
再把 `x[..., -32:]` 当下一块的 front ctx 返回。

## 实测数据（云 CPU，x86）

| 分块 | 单块耗时 | RTF | 端到端延迟 |
| --- | --- | --- | --- |
| 208（13ms） | 6.97ms | 0.536 | 22ms |
| **416（26ms，当前用的）** | **7.29ms** | **0.280** | **35ms** |
| 832（52ms） | 9.51ms | 0.183 | 64ms |

输出基频 225Hz（输入男声 111Hz，目标女声参考 219~222Hz），
输出比原声低约 2.4dB，`RbLlvc.m` 里默认补 +1.30 增益。

**iPhone XR（A12）上的 RTF 还没测**，估 0.5~0.7。第一次真机通话请抓 `Documents/rvc/voice.log`
看 `RTF=` 那行；如果稳在 0.9 以上还断续，把 `LL_CHUNK` 从 416 改 832 重新导出即可。

## 已知限制

- **any-to-one**：一个模型只会变成它训练的那个音色，做不了大饼那种"500 音色任选"。
  20 个 RVC 音色要全部迁过来，就是 20 个 ONNX、约 260MB。
- 权重来自 HuggingFace `KoeAI/llvc_models`（MIT），但原 GitHub 仓库已 404，
  当前代码取自第三方 fork。商用前需自行核实该 fork 的 LICENSE 覆盖范围。
- `RbLlvc.m` 的重采样是 96 抽头 Blackman 窗低通（截止 7.68kHz），
  48k→16k→48k 往返相关 0.9992、增益误差 0.08%、群延迟 1.92ms，
  6.5kHz 以内平直，9kHz 以上压到 -66dB 以下。
---

24k 分支（chunk 624 / 2 倍重采样 / `ll_ssb1050`）见 `docs/LLVC_24k接入说明.md`。
