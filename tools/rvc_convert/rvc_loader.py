"""RVC 推理核心的极简加载器（只保留导出用的部分）。

来源：rvc_infer/run_rvc.py 的 load_model / get_hub，去掉 wav 读写与命令行。
"""
import ast
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "lib_infer"))

import torch  # noqa: E402
from safetensors.torch import load_file  # noqa: E402
from transformers import HubertConfig, HubertModel  # noqa: E402

from infer.lib.infer_pack.models import (  # noqa: E402
    SynthesizerTrnMs256NSFsid,
    SynthesizerTrnMs768NSFsid,
)

CV = os.environ.get("CONTENTVEC_DIR", os.path.join(HERE, "contentvec"))

_hub = None


def get_hub():
    """ContentVec 768 维内容编码器（HuBERT + final_proj）。"""
    global _hub
    if _hub is not None:
        return _hub
    cfg = HubertConfig(**json.load(open(os.path.join(CV, "config.json"))))
    m = HubertModel(cfg)
    sd = load_file(os.path.join(CV, "model.safetensors"))
    sd = {k: v for k, v in sd.items() if not k.startswith("quantizer")}
    missing, unexpected = m.load_state_dict(sd, strict=False)
    print("[contentvec] missing=%d unexpected=%d" % (len(missing), len(unexpected)))

    fp = torch.load(os.path.join(CV, "final_proj.pt"), map_location="cpu")
    proj = torch.nn.Linear(768, 256)
    proj.weight.data.copy_(fp["weight"])
    proj.bias.data.copy_(fp["bias"])
    m.final_proj = proj
    m.eval()
    _hub = m
    return _hub


def load_model(pth):
    """按 pth 里的 config 还原 SynthesizerTrn，返回 (net, 采样率, 特征维度)。"""
    ck = torch.load(pth, map_location="cpu", weights_only=False)
    args = [
        ast.literal_eval(a) if isinstance(a, str) and a.startswith("[") else a
        for a in ck["config"]
    ]
    dim = ck["weight"]["enc_p.emb_phone.weight"].shape[1]
    cls = SynthesizerTrnMs768NSFsid if dim == 768 else SynthesizerTrnMs256NSFsid
    net = cls(*args, is_half=False)
    net.load_state_dict(ck["weight"], strict=False)
    net.eval()
    net.float()
    sr = str(ck.get("sr"))
    sr = {"32k": 32000, "40k": 40000, "48k": 48000}.get(sr, sr)
    return net, int(sr), dim
