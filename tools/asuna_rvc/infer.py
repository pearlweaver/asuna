"""RVC v2 voice conversion: piper WAV in, Asuna's voice out.

VoiceConverter loads the heavy model state once - HuBERT, the RVC
synthesizer, the FAISS index and the RMVPE pitch extractor - and reuses it for
every request. Calls are serialised by the serving process
(tools/asuna-rvc-server.py), because torch on CPU is the bottleneck.

The neural-network modules under _rvc/ are trimmed copies of the MIT-licensed
RVC inference code (see _rvc/LICENSE). The pipeline below follows upstream's
batch inference path (infer/vc/pipeline.py) with the CUDA and realtime
machinery removed: Asuna runs this on CPU only.

Settings come from the environment, exported by the asuna-rvc unit:
ASUNA_RVC_MODEL, ASUNA_RVC_INDEX, ASUNA_RVC_ASSETS, ASUNA_RVC_F0_METHOD,
ASUNA_RVC_INDEX_RATE, ASUNA_RVC_PROTECT, ASUNA_RVC_PITCH.
"""
import io
import os
from pathlib import Path

import faiss
import librosa
import numpy as np
import parselmouth
import soundfile as sf
import torch
import torch.nn.functional as F
from scipy import signal
from torch import nn
from transformers import HubertModel

from . import assets
from ._rvc import models, rmvpe

SAMPLE_RATE = 16000
WINDOW = 160  # samples per HuBERT frame at 16 kHz

# Chunking thresholds in seconds, from upstream's batch pipeline: long audio
# is cut at its quietest points to keep memory bounded. A TTS sentence is far
# below X_MAX, so most conversions are a single pass.
X_PAD = 3
X_QUERY = 10
X_CENTER = 60
X_MAX = 65

_HIGHPASS_B, _HIGHPASS_A = signal.butter(N=5, Wn=48, btype="high", fs=SAMPLE_RATE)


class _HubertModelWithFinalProj(HubertModel):
    """HuBERT plus the projection the RVC v1 checkpoints expect."""

    def __init__(self, config):
        super().__init__(config)
        self.final_proj = nn.Linear(config.hidden_size, config.classifier_proj_size)


def _env_float(name, default):
    try:
        return float(os.environ.get(name, default))
    except ValueError:
        return float(default)


def _env_int(name, default):
    try:
        return int(os.environ.get(name, default))
    except ValueError:
        return int(default)


class VoiceConverter:
    """The warm RVC model. One instance per process; the server serialises calls."""

    def __init__(
        self,
        model_path=None,
        index_path=None,
        assets_dir=None,
        f0_method=None,
        index_rate=None,
        protect=None,
        pitch=None,
        device="cpu",
    ):
        self.device = torch.device(device)
        self.f0_method = f0_method or os.environ.get("ASUNA_RVC_F0_METHOD", "rmvpe")
        self.index_rate = (
            float(index_rate)
            if index_rate is not None
            else _env_float("ASUNA_RVC_INDEX_RATE", 0.5)
        )
        self.protect = (
            float(protect)
            if protect is not None
            else _env_float("ASUNA_RVC_PROTECT", 0.33)
        )
        self.pitch = (
            int(pitch) if pitch is not None else _env_int("ASUNA_RVC_PITCH", 0)
        )
        self.f0_min = 50
        self.f0_max = 1100
        self.f0_mel_min = 1127 * np.log(1 + self.f0_min / 700)
        self.f0_mel_max = 1127 * np.log(1 + self.f0_max / 700)

        # Check the user's model/index BEFORE ensure_assets(): those two files
        # come from YuukiAsuna.zip, not a download, so on an offline first run
        # a missing model must be reported as such instead of after ~200 MB of
        # HuBERT/rmvpe fetching.
        self.model_path = Path(model_path) if model_path else assets.model_path()
        self.index_path = Path(index_path) if index_path else assets.index_path()
        for path in (self.model_path, self.index_path):
            if not path.is_file():
                raise RuntimeError(
                    "asuna-rvc: model file missing: %s\n"
                    "  YuukiAsuna.zip is unzipped into %s by the Nix activation; "
                    "check that the deployment ran." % (path, path.parent)
                )
        self.assets_dir = assets.ensure_assets(Path(assets_dir) if assets_dir else None)

        self.hubert = self._load_hubert()
        self.net_g, self.tgt_sr, self.if_f0, self.version = self._load_synthesizer(
            self.model_path
        )
        self.index = faiss.read_index(str(self.index_path))
        self.index_vectors = self.index.reconstruct_n(0, self.index.ntotal)
        self.rmvpe = rmvpe.RMVPE(
            str(self.assets_dir / "rmvpe" / "rmvpe.pt"), is_half=False,
            device=self.device,
        )
        # 1-D: models.py does emb_g(sid).unsqueeze(-1), so a 2-D sid would
        # produce a [b, 1, 256, 1] speaker embedding and break conv1d.
        self.sid = torch.tensor([0], device=self.device).long()

    # --- loading -----------------------------------------------------------

    def _load_hubert(self):
        model = _HubertModelWithFinalProj.from_pretrained(
            str(self.assets_dir / "hubert_base"),
            local_files_only=True,
        )
        # The published hubert_base weights are stored as fp16. CPU inference
        # (this machine has no GPU) needs fp32 or the first conv fails with
        # "Input type (torch.FloatTensor) and weight type (torch.HalfTensor)".
        return model.float().to(self.device).eval()

    def _load_synthesizer(self, pth_path):
        # The checkpoint is the user's own voice model, unpacked locally from
        # YuukiAsuna.zip; torch >= 2.6 defaults weights_only=True, which
        # refuses its pickled config.
        cpt = torch.load(str(pth_path), map_location="cpu", weights_only=False)
        cpt["config"][-3] = cpt["weight"]["emb_g.weight"].shape[0]
        if_f0 = cpt.get("f0", 1)
        version = cpt.get("version", "v1")
        if version == "v1":
            net_g = (
                models.SynthesizerTrnMs256NSFsid(*cpt["config"], is_half=False)
                if if_f0 == 1
                else models.SynthesizerTrnMs256NSFsid_nono(*cpt["config"])
            )
        else:
            net_g = (
                models.SynthesizerTrnMs768NSFsid(*cpt["config"], is_half=False)
                if if_f0 == 1
                else models.SynthesizerTrnMs768NSFsid_nono(*cpt["config"])
            )
        del net_g.enc_q
        net_g.load_state_dict(cpt["weight"], strict=False)
        net_g = net_g.float().eval().to(self.device)
        net_g.remove_weight_norm()
        return net_g, cpt["config"][-1], if_f0, version

    # --- public interface --------------------------------------------------

    def convert_wav(self, wav: bytes) -> bytes:
        """Convert one complete WAV file and return WAV bytes."""
        audio, sample_rate = sf.read(
            io.BytesIO(wav), dtype="float32", always_2d=True
        )
        audio = audio.mean(axis=1)
        if audio.size < 1000:
            raise ValueError("audio too short to convert")
        if sample_rate != SAMPLE_RATE:
            # res_type pinned: librosa's default is soxr_hq, and soxr is
            # not part of the declared environment. kaiser_best only
            # needs scipy, which is.
            audio = librosa.resample(
                audio,
                orig_sr=sample_rate,
                target_sr=SAMPLE_RATE,
                res_type="kaiser_best",
            )
        converted = self._convert(audio)
        # Upstream scales the waveform down only when it would clip;
        # PCM_16 would otherwise hard-clip the loudest frames.
        peak = np.abs(converted).max() / 0.99
        if peak > 1:
            converted = converted / peak
        out = io.BytesIO()
        sf.write(out, converted, self.tgt_sr, format="WAV", subtype="PCM_16")
        return out.getvalue()

    # --- pipeline ----------------------------------------------------------

    def _convert(self, audio):
        with torch.inference_mode():
            audio = signal.filtfilt(_HIGHPASS_B, _HIGHPASS_A, audio)

            # Cut points at the quietest sample, exactly like upstream: only
            # for audio longer than X_MAX. Short TTS sentences skip this.
            opt_ts = []
            if audio.shape[0] > X_MAX * SAMPLE_RATE:
                audio_pad = np.pad(audio, (WINDOW // 2, WINDOW // 2), mode="reflect")
                audio_sum = np.zeros_like(audio)
                for i in range(WINDOW):
                    audio_sum += np.abs(audio_pad[i : i - WINDOW])
                for t in range(
                    X_CENTER * SAMPLE_RATE, audio.shape[0], X_CENTER * SAMPLE_RATE
                ):
                    lo = max(t - X_QUERY * SAMPLE_RATE, 0)
                    hi = min(t + X_QUERY * SAMPLE_RATE, audio_sum.shape[0])
                    opt_ts.append(t - X_QUERY * SAMPLE_RATE + np.where(
                        audio_sum[lo:hi] == audio_sum[lo:hi].min()
                    )[0][0])

            t_pad = X_PAD * SAMPLE_RATE
            t_pad_tgt = X_PAD * self.tgt_sr
            audio_pad = np.pad(audio, (t_pad, t_pad), mode="reflect")
            p_len = audio_pad.shape[0] // WINDOW

            pitch = pitchf = None
            if self.if_f0 == 1:
                pitch, pitchf = self._get_f0(audio_pad, self.pitch)
                pitch = pitch[:p_len]
                pitchf = pitchf[:p_len].astype(np.float32)
                pitch = torch.tensor(pitch, device=self.device).unsqueeze(0).long()
                pitchf = (
                    torch.tensor(pitchf, device=self.device).unsqueeze(0).float()
                )

            audio_opt = []
            s = 0
            t = None
            for t in opt_ts:
                t = t // WINDOW * WINDOW
                if self.if_f0 == 1:
                    audio_opt.append(self._vc(
                        audio_pad[s : t + t_pad * 2 + WINDOW],
                        pitch[:, s // WINDOW : (t + t_pad * 2) // WINDOW],
                        pitchf[:, s // WINDOW : (t + t_pad * 2) // WINDOW],
                    )[t_pad_tgt : -t_pad_tgt])
                else:
                    audio_opt.append(self._vc(
                        audio_pad[s : t + t_pad * 2 + WINDOW]
                    )[t_pad_tgt : -t_pad_tgt])
                s = t
            if self.if_f0 == 1:
                audio_opt.append(self._vc(
                    audio_pad[t:],
                    pitch[:, t // WINDOW :] if t is not None else pitch,
                    pitchf[:, t // WINDOW :] if t is not None else pitchf,
                )[t_pad_tgt : -t_pad_tgt])
            else:
                audio_opt.append(self._vc(audio_pad[t:])[t_pad_tgt : -t_pad_tgt])

            return np.concatenate(audio_opt)

    def _get_f0(self, x, f0_up_key):
        if self.f0_method == "rmvpe":
            f0 = self.rmvpe.infer_from_audio(x, thred=0.03)
        elif self.f0_method == "pm":
            p_len = x.shape[0] // WINDOW + 1
            f0_min = 65
            l_pad = int(np.ceil(1.5 / f0_min * SAMPLE_RATE))
            r_pad = l_pad + 1
            sound = parselmouth.Sound(np.pad(x, (l_pad, r_pad)), SAMPLE_RATE)
            pitch = sound.to_pitch_ac(
                time_step=0.01,
                voicing_threshold=0.6,
                pitch_floor=f0_min,
                pitch_ceiling=self.f0_max,
            )
            f0 = pitch.selected_array["frequency"]
            if len(f0) < p_len:
                f0 = np.pad(f0, (0, p_len - len(f0)))
            f0 = f0[:p_len]
        else:
            raise ValueError("unsupported f0 method: %r" % (self.f0_method,))

        unvoiced = f0 == 0
        if np.any(~unvoiced):
            f0[unvoiced] = np.interp(
                np.where(unvoiced)[0], np.where(~unvoiced)[0], f0[~unvoiced]
            )
        f0 = f0 * pow(2, f0_up_key / 12)
        f0_backup = f0.copy()
        f0_mel = 1127 * np.log(1 + f0 / 700)
        f0_mel[f0_mel > 0] = (f0_mel[f0_mel > 0] - self.f0_mel_min) * 254 / (
            self.f0_mel_max - self.f0_mel_min
        ) + 1
        f0_mel[f0_mel <= 1] = 1
        f0_mel[f0_mel > 255] = 255
        f0_coarse = np.rint(f0_mel).astype(np.int32)
        return f0_coarse, f0_backup

    def _extract_features(self, feats):
        if self.version == "v1":
            outputs = self.hubert(
                input_values=feats,
                attention_mask=None,
                output_hidden_states=True,
                return_dict=True,
            )
            return self.hubert.final_proj(outputs.hidden_states[9])
        return self.hubert(
            input_values=feats,
            attention_mask=None,
            output_hidden_states=False,
            return_dict=True,
        ).last_hidden_state

    def _vc(self, audio0, pitch=None, pitchf=None):
        feats = torch.from_numpy(audio0).float()
        if feats.dim() == 2:  # stereo
            feats = feats.mean(-1)
        feats = feats.view(1, -1)
        with torch.no_grad():
            feats = self._extract_features(feats.to(self.device))

        if self.protect < 0.5 and pitch is not None and pitchf is not None:
            feats0 = feats.clone()
        if self.index_rate != 0:
            npy = feats[0].cpu().numpy().astype("float32")
            score, ix = self.index.search(npy, k=8)
            if (ix >= 0).all():
                weight = np.square(1 / score)
                weight /= weight.sum(axis=1, keepdims=True)
                npy = np.sum(
                    self.index_vectors[ix] * np.expand_dims(weight, axis=2), axis=1
                )
                feats = (
                    torch.from_numpy(npy).unsqueeze(0).to(self.device)
                    * self.index_rate
                    + (1 - self.index_rate) * feats
                )

        feats = F.interpolate(feats.permute(0, 2, 1), scale_factor=2).permute(0, 2, 1)
        if self.protect < 0.5 and pitch is not None and pitchf is not None:
            feats0 = F.interpolate(
                feats0.permute(0, 2, 1), scale_factor=2
            ).permute(0, 2, 1)

        p_len = audio0.shape[0] // WINDOW
        if feats.shape[1] < p_len:
            p_len = feats.shape[1]
        if pitch is not None and pitchf is not None:
            pitch = pitch[:, :p_len]
            pitchf = pitchf[:, :p_len]
            if pitch.shape[1] < p_len:
                pad = p_len - pitch.shape[1]
                pitch = F.pad(pitch, (0, pad))
                pitchf = F.pad(pitchf, (0, pad))

        if self.protect < 0.5 and pitch is not None and pitchf is not None:
            pitchff = pitchf.clone()
            pitchff[pitchf > 0] = 1
            pitchff[pitchf < 1] = self.protect
            pitchff = pitchff.unsqueeze(-1)
            feats = feats * pitchff + feats0 * (1 - pitchff)
            feats = feats.to(feats0.dtype)

        p_len_tensor = torch.tensor([p_len], device=self.device).long()
        with torch.no_grad():
            if self.if_f0 == 1:
                synthesized = self.net_g.infer(
                    feats, p_len_tensor, pitch, pitchf, self.sid
                )[0]
            else:
                synthesized = self.net_g.infer(feats, p_len_tensor, self.sid)[0]
        return synthesized[0, 0].data.cpu().float().numpy()
