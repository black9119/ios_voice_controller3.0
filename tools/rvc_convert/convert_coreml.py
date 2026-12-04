"""把单个 RVC pth 导出成 Core ML 融合模型（iOS 端可直接 predict 分块推理）。

模型契约（与 App 原生 RbRvc.m 对齐）：
    audio_in  float32 [1, 9600]   16kHz、600ms 窗
    f0        float32 [1, 60]     100fps 基频（Hz）
    semitones float32 [1]         额外变调半音
    audio_out float32 [1, 4800]   40k/48k、窗正中 120ms

用法：
    python convert_coreml.py --model .../05_男声01号/model.pth --out-dir out --name 05_男声01号
"""
import argparse
import os
import sys
import time

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import rvc_loader as R  # noqa: E402

WIN = 9600        # 600ms @16k
FRAMES = 12       # 窗正中 120ms 的内容帧数（100fps）
OUT_FRAMES = 4800  # 120ms @40k


class Fused(nn.Module):
    """ContentVec 前段 + Synthesizer 后段，打包成一个可 trace 的图。"""

    def __init__(self, net, hub, sr):
        super().__init__()
        self.net = net
        self.hub = hub
        self.sr = sr
        self.register_buffer("len_buf", torch.tensor([FRAMES], dtype=torch.long))
        self.register_buffer("sid", torch.zeros(1, dtype=torch.long))

    def forward(self, wav, f0, semitones):
        f = self.hub(wav, output_hidden_states=True).hidden_states[12]  # [1,30,768]
        f = F.interpolate(f.permute(0, 2, 1), scale_factor=2).permute(0, 2, 1)  # [1,60,768]
        f0s = f0 * torch.pow(2.0, semitones / 12.0)
        lo = 1127 * torch.log(1.0 + torch.tensor(50.0) / 700.0)
        hi = 1127 * torch.log(1.0 + torch.tensor(1100.0) / 700.0)
        m = 1127 * torch.log(1.0 + f0s / 700.0)
        m = torch.where(m > 0, (m - lo) * 254 / (hi - lo) + 1, torch.ones_like(m))
        m = torch.clamp(torch.round(m), 1, 255).long()
        mid = 24  # 60 帧里取 [24,36) 正好是窗中心 120ms
        feat = f[:, mid:mid + FRAMES, :]
        with torch.no_grad():
            y = self.net.infer(feat, self.len_buf, m[:, mid:mid + FRAMES],
                               f0s[:, mid:mid + FRAMES], self.sid)[0]
        return y[:, 0, :]


def stream_preview(net, hub, sr, src, out_wav, hop=1920):
    """按 600ms 窗 / 120ms 步进跑一遍，产出可试听的 wav（验证音质用）。"""
    import soundfile as sf
    import torchaudio

    x, srin = sf.read(src, always_2d=True)
    x = x.mean(axis=1).astype(np.float32)
    if srin != 16000:
        x = torchaudio.functional.resample(torch.from_numpy(x), srin, 16000).numpy()
    x = x / (np.abs(x).max() + 1e-9) * 0.95

    import parselmouth
    snd = parselmouth.Sound(x.astype(np.double), sampling_frequency=16000)
    f0 = snd.to_pitch_ac(time_step=0.01, voicing_threshold=0.6,
                         pitch_floor=50, pitch_ceiling=1100).selected_array["frequency"]

    m = Fused(net, hub, sr).eval()
    outs = []
    t0 = time.time()
    global_mid = 24
    for start in range(0, max(1, len(x) - WIN), hop):
        wav = x[start:start + WIN]
        if len(wav) < WIN:
            wav = np.pad(wav, (0, WIN - len(wav)))
        idx = start // 160 + global_mid
        f0w = f0[idx: idx + 60]
        if len(f0w) < 60:
            f0w = np.pad(f0w, (0, 60 - len(f0w)))
        with torch.no_grad():
            y = m(torch.from_numpy(wav)[None], torch.from_numpy(f0w.astype(np.float32))[None],
                  torch.zeros(1))
        outs.append(y[0].numpy())
    wav_out = np.concatenate(outs)
    sf.write(out_wav, wav_out, sr)
    print("[preview] %s  %.1fs 音频 / 推理 %.1fs  RTF=%.2f"
          % (out_wav, len(wav_out) / sr, time.time() - t0,
             (time.time() - t0) / max(1e-9, len(wav_out) / sr)))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--name", required=True)
    ap.add_argument("--src", default="")
    ap.add_argument("--skip-preview", action="store_true")
    a = ap.parse_args()

    os.makedirs(a.out_dir, exist_ok=True)
    net, sr, dim = R.load_model(a.model)
    net.remove_weight_norm()   # trace 前必须摘掉 weight_norm 钩子
    hub = R.get_hub()
    print("[model] %s sr=%d dim=%d" % (a.name, sr, dim))

    m = Fused(net, hub, sr).eval()
    wav = torch.zeros(1, WIN)
    f0 = torch.full((1, 60), 150.0)
    semi = torch.zeros(1)
    with torch.no_grad():
        y = m(wav, f0, semi)
    print("[torch] forward ok", tuple(y.shape))

    traced = torch.jit.trace(m, (wav, f0, semi), strict=False)
    print("[trace] ok")

    import coremltools as ct
    t0 = time.time()
    ml = ct.convert(
        traced,
        inputs=[
            ct.TensorType(name="audio_in", shape=(1, WIN), dtype=np.float32),
            ct.TensorType(name="f0", shape=(1, 60), dtype=np.float32),
            ct.TensorType(name="semitones", shape=(1,), dtype=np.float32),
        ],
        outputs=[ct.TensorType(name="audio_out", dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS16,
        compute_precision=ct.precision.FLOAT16,
        convert_to="mlprogram",
    )
    pkg = os.path.join(a.out_dir, a.name + ".mlpackage")
    ml.save(pkg)
    size = sum(os.path.getsize(os.path.join(dp, f))
               for dp, _, fs in os.walk(pkg) for f in fs)
    print("[coreml] convert %.0fs  saved %s  %.1f MB" % (time.time() - t0, pkg, size / 1e6))

    if a.src and not a.skip_preview:
        outw = os.path.join(a.out_dir, a.name + "_preview.wav")
        stream_preview(net, hub, sr, a.src, outw)


if __name__ == "__main__":
    main()
