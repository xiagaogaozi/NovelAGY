"""轻量级 UVR5 MDX-Net (ONNX) 离线人声分离模块（零 PyTorch/SciPy 依赖）。"""
from __future__ import annotations

import os
import subprocess
import sys
import threading
import wave
from pathlib import Path
from typing import Any

import numpy as np

DEFAULT_MODEL_NAME = "Kim_Vocal_2.onnx"
SAMPLE_RATE, N_FFT, DIM_F, DIM_T, HOP_LENGTH, COMPENSATE = 44100, 7680, 3072, 256, 1024, 1.009
_CHUNK_SIZE = HOP_LENGTH * (DIM_T - 1)


class VocalSeparator:
    """单例缓存的 MDX-Net ONNX 人声提取器（预计算窗归一化倒数以加速 ISTFT 重建）。"""

    def __init__(self, model_path: Path) -> None:
        self.model_path = Path(model_path)
        self._session: Any = None
        self._input_name = "input"
        self._lock = threading.Lock()
        self._window = np.hanning(N_FFT + 1)[:-1].astype(np.float32)
        # 预计算恒定长度的窗平方和倒数，避免每个 chunk 重复累加 256 次
        pad = N_FFT // 2
        wsum = np.zeros(_CHUNK_SIZE + 2 * pad, dtype=np.float32)
        wsq = self._window * self._window
        for t in range(DIM_T):
            pos = t * HOP_LENGTH
            wsum[pos : pos + N_FFT] += wsq
        self._inv_wsum = (1.0 / np.maximum(wsum, 1e-8))[None, :].astype(np.float32)

    def _ensure_session(self) -> Any:
        if self._session is not None:
            return self._session
        if not self.model_path.is_file():
            raise FileNotFoundError(f"人声分离模型不存在: {self.model_path}")
        import onnxruntime as ort

        opts = ort.SessionOptions()
        opts.intra_op_num_threads = min(2, max(1, os.cpu_count() or 2))
        opts.inter_op_num_threads = 1
        opts.enable_cpu_mem_arena = opts.enable_mem_pattern = False
        opts.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
        try:
            opts.add_session_config_entry("session.intra_op.allow_spinning", "0")
        except Exception:
            pass
        self._session = ort.InferenceSession(str(self.model_path), sess_options=opts, providers=["CPUExecutionProvider"])
        self._input_name = self._session.get_inputs()[0].name
        return self._session

    def _stft(self, chunk: np.ndarray) -> np.ndarray:
        pad = N_FFT // 2
        padded = np.pad(chunk, ((0, 0), (pad, pad)), mode="reflect")
        s0, s1 = padded.strides
        frames = np.lib.stride_tricks.as_strided(padded, shape=(2, DIM_T, N_FFT), strides=(s0, HOP_LENGTH * s1, s1))
        spec = np.transpose(np.fft.rfft(frames * self._window, axis=-1)[:, :, :DIM_F], (0, 2, 1))
        out = np.empty((1, 4, DIM_F, DIM_T), dtype=np.float32)
        out[0, 0], out[0, 1], out[0, 2], out[0, 3] = spec[0].real, spec[0].imag, spec[1].real, spec[1].imag
        return out

    def _istft(self, spec_out: np.ndarray) -> np.ndarray:
        full = np.zeros((2, N_FFT // 2 + 1, DIM_T), dtype=np.complex64)
        full[0, :DIM_F] = spec_out[0, 0] + 1j * spec_out[0, 1]
        full[1, :DIM_F] = spec_out[0, 2] + 1j * spec_out[0, 3]
        frames = np.fft.irfft(np.transpose(full, (0, 2, 1)), n=N_FFT, axis=-1).astype(np.float32) * self._window
        pad = N_FFT // 2
        out = np.zeros((2, _CHUNK_SIZE + 2 * pad), dtype=np.float32)
        for t in range(DIM_T):
            pos = t * HOP_LENGTH
            out[:, pos : pos + N_FFT] += frames[:, t, :]
        return (out * self._inv_wsum)[:, pad : pad + _CHUNK_SIZE]

    def separate_stereo(self, audio_stereo: np.ndarray) -> np.ndarray:
        if audio_stereo.ndim != 2 or audio_stereo.shape[0] != 2:
            raise ValueError("audio_stereo must have shape (2, N)")
        n = int(audio_stereo.shape[1])
        if n == 0:
            return audio_stereo.copy()
        trim = N_FFT // 2
        gen_size = _CHUNK_SIZE - 2 * trim
        pad_end = (gen_size - (n % gen_size)) % gen_size
        padded = np.pad(audio_stereo.astype(np.float32, copy=False), ((0, 0), (trim, trim + pad_end)), mode="constant")
        with self._lock:
            sess = self._ensure_session()
            pieces = []
            for start in range(0, n, gen_size):
                chunk = padded[:, start : start + _CHUNK_SIZE]
                if chunk.shape[1] < _CHUNK_SIZE:
                    chunk = np.pad(chunk, ((0, 0), (0, _CHUNK_SIZE - chunk.shape[1])), mode="constant")
                pred = sess.run(None, {self._input_name: self._stft(chunk)})[0]
                pieces.append(self._istft(pred)[:, trim : _CHUNK_SIZE - trim])
        return np.clip(np.concatenate(pieces, axis=1)[:, :n] * COMPENSATE, -1.0, 1.0)

    def separate_wav_file(self, in_stereo_wav: Path, out_stereo_wav: Path) -> None:
        with wave.open(str(in_stereo_wav), "rb") as wf:
            n_ch, sw, sr, raw = wf.getnchannels(), wf.getsampwidth(), wf.getframerate(), wf.readframes(wf.getnframes())
        if sr != SAMPLE_RATE or sw != 2:
            raise ValueError(f"输入 WAV 必须为 44.1kHz 16-bit PCM，实际为 {sr}Hz {sw * 8}-bit")
        pcm = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
        stereo = np.stack([pcm, pcm], axis=0) if n_ch == 1 else (pcm.reshape(-1, 2).T if n_ch == 2 else pcm.reshape(-1, n_ch)[:, :2].T)
        interleaved = np.clip(np.round(self.separate_stereo(stereo).T * 32767.0), -32768, 32767).astype(np.int16)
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
        if key not in _CACHED_SEPARATORS:
            _CACHED_SEPARATORS[key] = VocalSeparator(model_path)
        return _CACHED_SEPARATORS[key]


def separate_wav_file_isolated(model_path: Path, in_stereo_wav: Path, out_stereo_wav: Path, timeout: int = 300) -> None:
    """在一次性独立子进程中执行 ONNX 人声分离，退出后由操作系统 100% 回收推理内存。"""
    proc = subprocess.run([sys.executable, str(Path(__file__).resolve()), str(model_path), str(in_stereo_wav), str(out_stereo_wav)], capture_output=True, text=True, timeout=timeout)
    if proc.returncode != 0:
        raise RuntimeError(f"人声分离孤立子进程退出异常 ({proc.returncode}): {(proc.stderr or proc.stdout or '').strip()[-400:]}")


if __name__ == "__main__":
    if len(sys.argv) != 4:
        print("Usage: python vocal_separator.py <model.onnx> <in.wav> <out.wav>", file=sys.stderr)
        sys.exit(2)
    VocalSeparator(Path(sys.argv[1])).separate_wav_file(Path(sys.argv[2]), Path(sys.argv[3]))
