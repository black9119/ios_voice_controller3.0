#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
RVC → CoreML 导出（端侧单模型融合版）

目标产物：Documents/rvc/<voice>.mlmodelc
    audio    Float32 [1, 1920]   16kHz / 120ms
    sid      Int32   [1]
    semitones Float32 [1]
    audio    Float32 [1, 4800]   40kHz / 120ms

用法：
    python tools/export_rvc_coreml.py \
        --pth  B:/voice/pkg_first/rvc/assets/weights/male_youth_e25_s3775.pth \
        --cfg  B:/voice/pkg_first/rvc/configs/v2/40k.json \
        --hubert B:/voice/pkg_first/rvc/assets/hubert/hubert_base.pt \
        --voice male_youth \
        --out  B:/voice/models

注意：本脚本依赖 coremltools>=7、torch>=2.1、fairseq。
融合模型里包含 f0 估计（torch 自相关）+ HuBERT 编码 + 生成器，
所以手机端只要一次 prediction 就拿到波形。
"""

import argparse
import json
import os
import sys

import numpy as np
import torch
import torch.nn as nn

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "rvc"))

SR_IN = 16000
SR_OUT = 40000
CHUNK_IN = 1920   # 120ms
CHUNK_OUT = 4800


# ---------------- f0：纯 torch 自相关，可 trace ----------------
class PitchTracker(nn.Module):
    """20ms 窗 / 10ms 步进，归一化自相关取峰，返回 Hz。

    输入 [1, 1920] @16k → 输出 [1, 12] @100fps（120ms = 12 帧）
    """

    def __init__(self, sr=SR_IN, win=320, hop=160, fmin=60, fmax=500):
        super().__init__()
        self.sr = sr
        self.win = win
        self.hop = hop
        self.lag_min = int(sr / fmax)
        self.lag_max = int(sr / fmin)

    def forward(self, audio):
        # 帧化
        frames = audio.unfold(-1, self.win, self.hop)  # [1, T, win]
        frames = frames - frames.mean(-1, keepdim=True)  # 去直流
        spec = torch.fft.rfft(frames, n=2 * self.win)
        ac = torch.fft.irfft(spec * torch.conj(spec), n=2 * self.win)[..., : self.win]
        ac = ac / (ac[..., :1] + 1e-8)
        lags = ac[..., self.lag_min : self.lag_max + 1]
        best = lags.argmax(-1) + self.lag_min
        f0 = self.sr / best.float()
        # 低能量帧判为无声
        energy = frames.pow(2).mean(-1)
        f0 = torch.where(energy < 1e-6, torch.zeros_like(f0), f0)
        return f0  # [1, T]


# ---------------- HuBERT：fairseq 编码器 ----------------
class HubertWrapper(nn.Module):
    def __init__(self, ckpt_path):
        super().__init__()
        import fairseq  # 延迟导入，避免无 fairseq 环境下报错

        models, _, _ = fairseq.checkpoint_utils.load_model_ensemble_and_task(
            [ckpt_path]
        )
        model = models[0]
        self.model = model
        self.layer = 12

    def forward(self, audio):
        # audio: [1, T] @16k
        feats = self.model.extract_features(
            audio, padding_mask=None, output_layer=self.layer
        )[0]
        return feats  # [1, T/320, 768]


# ---------------- 生成器 ----------------
def load_generator(pth_path, cfg_path):
    from infer.lib.infer_pack.models import SynthesizerTrnMs768NSFsid

    with open(cfg_path, "r") as f:
        cfg = json.load(f)
    net = SynthesizerTrnMs768NSFsid(
        cfg["data"]["filter_length"] // 2 + 1,
        cfg["train"]["segment_size"] // cfg["data"]["hop_length"],
        **cfg["model"],
    )
    cpt = torch.load(pth_path, map_location="cpu")
    net.load_state_dict(cpt["model"], strict=False)
    net.eval()
    net.remove_weight_norm()
    return net, cfg


# ---------------- 融合 ----------------
class RvcFused(nn.Module):
    def __init__(self, net, hubert, cfg, semitones=0.0):
        super().__init__()
        self.net = net
        self.hubert = hubert
        self.pitch = PitchTracker()
        self.hop = cfg["data"]["hop_length"]
        self.filter_length = cfg["data"]["filter_length"]
        self.win_length = cfg["data"]["win_length"]
        self.semitones = semitones
        self.register_buffer("w", torch.hann_window(self.win_length))
        # f0 量化表（RVC 的 256 bin）
        self.register_buffer("f0_bins", torch.linspace(0, 255, 256))

    def _mel(self, audio40):
        spec = torch.stft(
            audio40,
            self.filter_length,
            self.hop,
            window=self.w,
            center=False,
            return_complex=True,
        ).abs()
        mel_fb = torch.from_numpy(_mel_filterbank()).float()
        return torch.matmul(mel_fb, spec)

    def _f0_quant(self, f0_hz):
        f0_mel = 1127 * torch.log1p(f0_hz / 700.0)
        f0_mel_min, f0_mel_max = 1127 * np.log1p(50 / 700), 1127 * np.log1p(1100 / 700)
        f0_mel = (f0_mel - f0_mel_min) * 255 / (f0_mel_max - f0_mel_min) + 1
        f0_mel = torch.clamp(f0_mel, 1, 255)
        return f0_mel.long(), f0_hz

    def forward(self, audio, sid, semitones):
        # audio [1, 1920] @16k
        f0 = self.pitch(audio)  # [1, 12] @100fps
        f0 = f0 * torch.pow(2.0, semitones / 12.0)
        feats = self.hubert(audio)  # [1, 6, 768]
        # 频率轴对齐：hubert 100fps，f0 100fps → 直接取最短
        n = min(feats.shape[1], f0.shape[1])
        feats = feats[:, :n, :].transpose(1, 2)
        pitchq, pitchf = self._f0_quant(f0[:, :n])
        sid_t = torch.zeros(1, dtype=torch.long)
        length = torch.tensor([n], dtype=torch.long)
        y = self.net.infer(
            feats,
            length,
            pitchq,
            pitchf,
            sid_t,
            None,
            torch.tensor(1.0),
        )[0]
        return y


def _mel_filterbank():
    """40k / 128 mel，与训练一致（librosa 风格）。"""
    import librosa

    fb = librosa.filters.mel(sr=SR_OUT, n_fft=2048, n_mels=128, fmin=0, fmax=None)
    return fb.astype(np.float32)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pth", required=True)
    ap.add_argument("--cfg", required=True)
    ap.add_argument("--hubert", required=True)
    ap.add_argument("--voice", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--semitones", type=float, default=0.0)
    args = ap.parse_args()

    net, cfg = load_generator(args.pth, args.cfg)
    hub = HubertWrapper(args.hubert)
    model = RvcFused(net, hub, cfg, semitones=args.semitones).eval()

    example_audio = torch.zeros(1, CHUNK_IN)
    example_sid = torch.zeros(1, dtype=torch.long)
    example_semi = torch.zeros(1)

    with torch.no_grad():
        traced = torch.jit.trace(
            model, (example_audio, example_sid, example_semi), strict=False
        )

    import coremltools as ct

    mlmodel = ct.convert(
        traced,
        inputs=[
            ct.TensorType(name="audio", shape=(1, CHUNK_IN), dtype=np.float32),
            ct.TensorType(name="sid", shape=(1,), dtype=np.int32),
            ct.TensorType(name="semitones", shape=(1,), dtype=np.float32),
        ],
        outputs=[ct.TensorType(name="audio_out", dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS16,
        compute_precision=ct.precision.FLOAT16,
        convert_to="mlprogram",
    )
    mlmodel.short_description = f"RVC 端侧变声 - {args.voice}"
    mlmodel.author = "ios_voice_controller"

    os.makedirs(args.out, exist_ok=True)
    path = os.path.join(args.out, f"{args.voice}.mlpackage")
    mlmodel.save(path)
    print("导出成功:", path)


if __name__ == "__main__":
    main()
