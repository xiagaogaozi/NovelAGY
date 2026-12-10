"""轻量级 UVR5 MDX-Net (ONNX) 离线人声分离模块。

零 PyTorch / SciPy 依赖：仅使用 onnxruntime + numpy + wave 实现与 UVR5
Kim_Vocal_2.onnx 完全对齐的 STFT / ISTFT 与边缘重叠拼接，用于在低配 CPU
沙盒中将参考音频中的 BGM、配乐和环境噪声剥离为纯净干声。
"""

from __future__ import annotations

import os
import threading
import wave
from pathlib import Path
from typing import Any

import numpy as np

# UVR5 官方 Kim_Vocal_2.onnx 参数（经 ONNX 输入张量 [B, 4, 3072, 256] 验证）
DEFAULT_MODEL_NAME = "Kim_Vocal_2.onnx"
SAMPLE_RATE = 44100
N_FFT = 7680
DIM_F = 3072
DIM_T = 256
HOP_LENGTH = 1024
COMPENSATE = 1.009


class VocalSeparator:
    """单例缓存的 MDX-Net ONNX 人声提取器（线程安全）。"""

    def __init__(self, model_path: Path) -> None:
        self.model_path = Path(model_path)
        self._session: Any = None
        self._input_name: str = "input"
        self._lock = threading.Lock()
        self._window = np.hanning(N_FFT + 1)[:-1].astype(np.float32)
        self._window_sq = (self._window * self._window).astype(np.float32)

    def _ensure_session(self) -> Any:
        if self._session is not None:
            return self._session
        if not self.model_path.is_file():
            raise FileNotFoundError(f"人声分离模型不存在: {self.model_path}")
        import onnxruntime as ort

        opts = ort.SessionOptions()
        opts.intra_op_num_threads = min(3, max(1, os.cpu_count() or 2))
        opts.inter_op_num_threads = 1
        opts.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
        try:
            opts.add_session_config_entry("session.intra_op.allow_spinning", "0")
        except Exception:
            pass
        sess = ort.InferenceSession(
            str(self.model_path),
            sess_options=opts,
            providers=["CPUExecutionProvider"],
        )
        self._input_name = sess.get_inputs()[0].name
        self._session = sess
        return sess

    def _stft(self, chunk: np.ndarray) -> np.ndarray:
        """将 (2, chunk_size) 立体声波形转为 ONNX 输入 (1, 4, DIM_F, DIM_T)。"""
        pad = N_FFT // 2
        padded = np.pad(chunk, ((0, 0), (pad, pad)), mode="reflect")
        # 利用 stride_tricks 零拷贝构帧：(2, DIM_T, N_FFT)
        s0, s1 = padded.strides
        frames = np.lib.stride_tricks.as_strided(
            padded,
            shape=(2, DIM_T, N_FFT),
            strides=(s0, HOP_LENGTH * s1, s1),
        )
        windowed = frames * self._window
        spec = np.fft.rfft(windowed, axis=-1)[:, :, :DIM_F]  # (2, DIM_T, DIM_F)
        spec = np.transpose(spec, (0, 2, 1))  # (2, DIM_F, DIM_T)
        out = np.empty((1, 4, DIM_F, DIM_T), dtype=np.float32)
        out[0, 0] = spec[0].real
        out[0, 1] = spec[0].imag
        out[0, 2] = spec[1].real
        out[0, 3] = spec[1].imag
        return out

    def _istft(self, spec_out: np.ndarray, chunk_size: int) -> np.ndarray:
        """将 ONNX 输出 (1, 4, DIM_F, DIM_T) 精确重建为 (2, chunk_size) 立体声波形。"""
        n_bins = N_FFT // 2 + 1
        full = np.zeros((2, n_bins, DIM_T), dtype=np.complex64)
        full[0, :DIM_F] = spec_out[0, 0] + 1j * spec_out[0, 1]
        full[1, :DIM_F] = spec_out[0, 2] + 1j * spec_out[0, 3]

        frames = np.fft.irfft(np.transpose(full, (0, 2, 1)), n=N_FFT, axis=-1).astype(np.float32)
        frames *= self._window

        pad = N_FFT // 2
        total_len = chunk_size + 2 * pad
        out = np.zeros((2, total_len), dtype=np.float32)
        wsum = np.zeros(total_len, dtype=np.float32)
        for t in range(DIM_T):
            pos = t * HOP_LENGTH
            out[:, pos : pos + N_FFT] += frames[:, t, :]
            wsum[pos : pos + N_FFT] += self._window_sq

        wsum = np.maximum(wsum, 1e-8)
        out /= wsum[None, :]
        return out[:, pad : pad + chunk_size]

    def separate_stereo(self, audio_stereo: np.ndarray) -> np.ndarray:
        """对 shape=(2, N), float32 [-1, 1], 44.1kHz 音频提取纯人声干声。"""
        if audio_stereo.ndim != 2 or audio_stereo.shape[0] != 2:
            raise ValueError("audio_stereo must have shape (2, N)")
        n_samples = int(audio_stereo.shape[1])
        if n_samples == 0:
            return audio_stereo.copy()

        chunk_size = HOP_LENGTH * (DIM_T - 1)  # 261120 (~5.92s)
        trim = N_FFT // 2  # 3840 (~0.087s)
        gen_size = chunk_size - 2 * trim  # 253440 (~5.75s)

        pad_end = gen_size - (n_samples % gen_size)
        if pad_end == gen_size:
            pad_end = 0
        padded = np.pad(
            audio_stereo.astype(np.float32, copy=False),
            ((0, 0), (trim, trim + pad_end)),
            mode="constant",
        )

        with self._lock:
            sess = self._ensure_session()
            pieces: list[np.ndarray] = []
            for start in range(0, n_samples, gen_size):
                chunk = padded[:, start : start + chunk_size]
                if chunk.shape[1] < chunk_size:
                    chunk = np.pad(chunk, ((0, 0), (0, chunk_size - chunk.shape[1])), mode="constant")
                inp = self._stft(chunk)
                pred = sess.run(None, {self._input_name: inp})[0]
                rec = self._istft(pred, chunk_size)
                pieces.append(rec[:, trim : chunk_size - trim])

        vocals = np.concatenate(pieces, axis=1)[:, :n_samples]
        vocals *= COMPENSATE
        return np.clip(vocals, -1.0, 1.0)

    def separate_wav_file(self, in_stereo_wav: Path, out_stereo_wav: Path) -> None:
        """读取 44.1kHz 16-bit 立体声 WAV，提取纯人声后写入目标 WAV。"""
        with wave.open(str(in_stereo_wav), "rb") as wf:
            n_ch = wf.getnchannels()
            sw = wf.getsampwidth()
            sr = wf.getframerate()
            raw = wf.readframes(wf.getnframes())
        if sr != SAMPLE_RATE or sw != 2:
            raise ValueError(f"输入 WAV 必须为 44.1kHz 16-bit PCM，实际为 {sr}Hz {sw*8}-bit")

        pcm = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
        if n_ch == 1:
            stereo = np.stack([pcm, pcm], axis=0)
        elif n_ch == 2:
            stereo = pcm.reshape(-1, 2).T
        else:
            stereo = pcm.reshape(-1, n_ch)[:, :2].T

        vocals = self.separate_stereo(stereo)
        interleaved = np.clip(np.round(vocals.T * 32767.0), -32768, 32767).astype(np.int16)

        out_stereo_wav.parent.mkdir(parents=True, exist_ok=True)
        with wave.open(str(out_stereo_wav), "wb") as wf:
            wf.setnchannels(2)
            wf.setsampwidth(2)
            wf.setframerate(SAMPLE_RATE)
            wf.writeframes(interleaved.tobytes())


_CACHED_SEPARATORS: dict[str, VocalSeparator] = {}
_CACHE_LOCK = threading.Lock()


def get_vocal_separator(model_path: Path) -> VocalSeparator:
    key = str(model_path.resolve())
    with _CACHE_LOCK:
        sep = _CACHED_SEPARATORS.get(key)
        if sep is None:
            sep = VocalSeparator(model_path)
            _CACHED_SEPARATORS[key] = sep
        return sep
