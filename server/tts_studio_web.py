"""独立的 Drama 3 TTS 网页音色工坊与安全推理网关（供 Cloudflare Tunnel / 自定义域名挂载）。

设计红线：
1. 与 NovelAGY 主服务（小说/AGY/Colab 开关机）完全物理隔离，仅暴露：
   - 网页版音色工坊（口令解锁后可上传 MP3 炼音色、查看/试听/删除已保存音色、只读查看 Colab 是否开机）；
   - Drama 3 推理接口白名单反代（/v1/tts、/v1/audio/speech、/v1/health、/v1/voices、/v1/models 等）。
2. 绝不开放 Colab 开机、关机、查额度、以及 Drama 3 /v1/admin/* 管理接口。
3. 转发至 Colab 推理接口时强制剥离所有访客 IP 头（CF-Connecting-IP / X-Forwarded-For 等），
   且所有对 Google 的控制均仅由家宽沙盒发起，Google 永远看不到访客 IP。
"""
from __future__ import annotations

import asyncio
import hmac
from typing import Any

import httpx
from fastapi import Depends, FastAPI, File, Form, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, Response
from pydantic import BaseModel

from colab_controller import ColabController

# 转发至上游推理服务时必须剥离的逐跳头与访客隐私 IP 头
_STRIP_REQUEST_HEADERS = frozenset(
    {
        "host",
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailers",
        "transfer-encoding",
        "upgrade",
        "content-length",
        "cf-connecting-ip",
        "cf-connecting-ipv6",
        "cf-ipcountry",
        "cf-ray",
        "cf-visitor",
        "cf-worker",
        "true-client-ip",
        "x-forwarded-for",
        "x-forwarded-host",
        "x-forwarded-proto",
        "x-real-ip",
        "forwarded",
    }
)

_STRIP_RESPONSE_HEADERS = frozenset(
    {
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailers",
        "transfer-encoding",
        "upgrade",
        "content-length",
    }
)


class TTSPreviewReq(BaseModel):
    voice_id: str = ""
    text: str = "你好，这是 Drama 3 音色工坊在线合成试听。"
    speed: float = 1.0


STUDIO_HTML = """<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
<title>Drama 3 音色工坊 · TTS 控制台</title>
<style>
  :root {
    --bg: #0f0f11;
    --surface: #17171a;
    --elevated: #212126;
    --border: #2c2c33;
    --text: #f1f1f4;
    --muted: #9898a6;
    --accent: #3b82f6;
    --accent-hover: #2563eb;
    --green: #22c55e;
    --orange: #f59e0b;
    --red: #ef4444;
    --radius: 14px;
  }
  * { box-sizing: border-box; }
  html, body {
    margin: 0; padding: 0;
    background: var(--bg); color: var(--text);
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Microsoft YaHei", sans-serif;
    line-height: 1.5;
    -webkit-font-smoothing: antialiased;
  }
  .wrap { max-width: 860px; margin: 0 auto; padding: 20px 16px 56px; }
  .header {
    display: flex; align-items: center; justify-content: space-between; gap: 12px;
    margin-bottom: 18px;
  }
  .brand { display: flex; align-items: center; gap: 10px; }
  .logo {
    width: 36px; height: 36px; border-radius: 10px;
    background: linear-gradient(135deg, #3b82f6, #8b5cf6);
    display: flex; align-items: center; justify-content: center;
    font-weight: 700; font-size: 16px; color: #fff;
  }
  .brand h1 { margin: 0; font-size: 18px; font-weight: 700; }
  .brand p { margin: 0; font-size: 12px; color: var(--muted); }
  .card {
    background: var(--surface); border: 1px solid var(--border);
    border-radius: var(--radius); padding: 18px; margin-bottom: 16px;
  }
  .card-title {
    display: flex; align-items: center; justify-content: space-between; gap: 10px;
    margin: 0 0 14px; font-size: 15px; font-weight: 600;
  }
  .badge {
    display: inline-flex; align-items: center; gap: 6px;
    padding: 4px 10px; border-radius: 999px; font-size: 12px; font-weight: 600;
    background: var(--elevated); color: var(--muted);
  }
  .badge.online { background: rgba(34,197,94,0.16); color: #4ade80; }
  .badge.starting { background: rgba(245,158,11,0.16); color: #fbbf24; }
  .badge.offline { background: rgba(148,163,184,0.14); color: #a1a1aa; }
  .dot { width: 8px; height: 8px; border-radius: 50%; background: currentColor; }
  .grid-stats {
    display: grid; grid-template-columns: repeat(auto-fit, minmax(150px, 1fr));
    gap: 10px; margin-bottom: 12px;
  }
  .stat {
    background: var(--elevated); border-radius: 10px; padding: 10px 12px;
  }
  .stat .k { font-size: 11px; color: var(--muted); }
  .stat .v { font-size: 14px; font-weight: 600; margin-top: 2px; word-break: break-all; }
  .row { display: flex; gap: 10px; flex-wrap: wrap; align-items: center; }
  .field { display: flex; flex-direction: column; gap: 6px; margin-bottom: 12px; flex: 1; min-width: 140px; }
  label { font-size: 12px; color: var(--muted); font-weight: 500; }
  input[type="text"], input[type="password"], input[type="number"], textarea {
    width: 100%; background: var(--elevated); color: var(--text);
    border: 1px solid var(--border); border-radius: 10px;
    padding: 10px 12px; font-size: 14px; outline: none;
  }
  input:focus, textarea:focus { border-color: var(--accent); }
  textarea { resize: vertical; min-height: 64px; font-family: inherit; }
  .file-drop {
    border: 1.5px dashed var(--border); border-radius: 12px; padding: 18px;
    text-align: center; cursor: pointer; background: rgba(255,255,255,0.015);
    transition: border-color .15s, background .15s; margin-bottom: 12px;
  }
  .file-drop:hover, .file-drop.drag { border-color: var(--accent); background: rgba(59,130,246,0.08); }
  .btn {
    display: inline-flex; align-items: center; justify-content: center; gap: 6px;
    border: none; border-radius: 10px; padding: 10px 16px;
    font-size: 14px; font-weight: 600; cursor: pointer;
    background: var(--accent); color: #fff; transition: opacity .15s, background .15s;
  }
  .btn:hover { background: var(--accent-hover); }
  .btn:disabled { opacity: 0.5; cursor: not-allowed; }
  .btn-ghost { background: var(--elevated); color: var(--text); border: 1px solid var(--border); padding: 7px 12px; font-size: 12px; }
  .btn-ghost:hover { background: #2a2a31; }
  .btn-danger { background: rgba(239,68,68,0.16); color: #f87171; border: 1px solid rgba(239,68,68,0.28); padding: 7px 11px; font-size: 12px; }
  .btn-danger:hover { background: rgba(239,68,68,0.26); }
  .hint { font-size: 12px; color: var(--muted); }
  .msg {
    padding: 10px 12px; border-radius: 10px; font-size: 13px; margin-top: 10px; display: none;
  }
  .msg.ok { display: block; background: rgba(34,197,94,0.14); color: #86efac; border: 1px solid rgba(34,197,94,0.3); }
  .msg.err { display: block; background: rgba(239,68,68,0.14); color: #fca5a5; border: 1px solid rgba(239,68,68,0.3); }
  .voice-item {
    background: var(--elevated); border: 1px solid var(--border);
    border-radius: 12px; padding: 14px; margin-bottom: 10px;
  }
  .voice-head {
    display: flex; align-items: center; justify-content: space-between; gap: 8px; flex-wrap: wrap;
    margin-bottom: 6px;
  }
  .voice-id { font-size: 15px; font-weight: 700; color: #fff; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
  .voice-meta { font-size: 12px; color: var(--muted); }
  .voice-transcript {
    font-size: 13px; color: #d4d4dc; background: rgba(0,0,0,0.22);
    border-radius: 8px; padding: 8px 10px; margin: 8px 0 10px; word-break: break-word;
  }
  audio { width: 100%; height: 36px; border-radius: 8px; }
  .lock-screen {
    min-height: 100vh; display: flex; align-items: center; justify-content: center; padding: 20px;
  }
  .lock-card { width: 100%; max-width: 390px; }
  .hidden { display: none !important; }
  .endpoint-box {
    display: flex; align-items: center; justify-content: space-between; gap: 8px;
    background: var(--elevated); border-radius: 10px; padding: 8px 12px;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; color: #cbd5e1;
  }
</style>
</head>
<body>

<div id="lockView" class="lock-screen">
  <div class="card lock-card">
    <div class="brand" style="margin-bottom:16px;">
      <div class="logo">D3</div>
      <div>
        <h1>Drama 3 音色工坊</h1>
        <p>请输入访问口令解锁（与 TTS API Key 一致）</p>
      </div>
    </div>
    <form id="unlockForm">
      <div class="field">
        <label for="keyInput">访问口令</label>
        <input id="keyInput" type="password" placeholder="输入 API Key 口令..." autocomplete="current-password" required />
      </div>
      <button class="btn" type="submit" style="width:100%;">解锁进入</button>
      <div id="lockMsg" class="msg"></div>
    </form>
  </div>
</div>

<div id="appView" class="wrap hidden">
  <div class="header">
    <div class="brand">
      <div class="logo">D3</div>
      <div>
        <h1>Drama 3 音色工坊</h1>
        <p>上传 MP3 自动炼音色 · 音色试听 · Colab 只读状态</p>
      </div>
    </div>
    <div class="row">
      <a class="btn btn-ghost" href="/admin" style="text-decoration:none;">多 Key / 声音库后台</a>
      <button class="btn btn-ghost" type="button" onclick="refreshAll()">刷新状态</button>
      <button class="btn btn-ghost" type="button" onclick="logout()">锁定退出</button>
    </div>
  </div>

  <div class="card">
    <div class="card-title">
      <span>Colab 云端 GPU 状态（只读）</span>
      <span id="statusBadge" class="badge offline"><span class="dot"></span>检测中...</span>
    </div>
    <div class="grid-stats">
      <div class="stat"><div class="k">显卡型号</div><div id="statGpu" class="v">-</div></div>
      <div class="stat"><div class="k">显存占用</div><div id="statVram" class="v">-</div></div>
      <div class="stat"><div class="k">本次运行时长</div><div id="statUptime" class="v">-</div></div>
      <div class="stat"><div class="k">已保存音色</div><div id="statVoices" class="v">-</div></div>
    </div>
    <div id="statMessage" class="hint" style="margin-bottom:10px;"></div>
    <div class="endpoint-box">
      <span id="endpointText"></span>
      <button class="btn btn-ghost" type="button" onclick="copyText(location.origin)">复制地址</button>
    </div>
  </div>

  <div class="card">
    <div class="card-title">
      <span>上传音频炼制专属音色</span>
      <span class="hint">支持 MP3 / WAV / M4A，自动裁剪并离线识别台词</span>
    </div>
    <form id="cloneForm">
      <div id="fileDrop" class="file-drop" onclick="document.getElementById('audioFile').click()">
        <div id="fileLabel" style="font-size:14px; font-weight:600;">点击或拖拽上传 MP3 / WAV / M4A 音频</div>
        <div class="hint" style="margin-top:4px;">建议人声清晰、无强背景音乐，最佳时长 6 ~ 15 秒</div>
        <input id="audioFile" type="file" accept=".mp3,.wav,.m4a,.ogg,.flac,.aac,audio/*" style="display:none;" />
      </div>
      <div id="localPreviewWrap" class="hidden" style="margin-bottom:12px;">
        <label style="display:block; margin-bottom:6px;">本地音频试听（可先听清再填下方截取起止秒数）</label>
        <audio id="localPreviewAudio" controls></audio>
      </div>
      <div class="row">
        <div class="field" style="flex:2;">
          <label for="voiceIdInput">音色 ID（必填，字母/数字/下划线/短横线）</label>
          <input id="voiceIdInput" type="text" placeholder="例如 mucheng 或 zhiji" required pattern="[A-Za-z0-9_-]{1,40}" />
        </div>
        <div class="field">
          <label for="startSecInput">起始秒（可选）</label>
          <input id="startSecInput" type="number" step="0.1" min="0" placeholder="如 0" />
        </div>
        <div class="field">
          <label for="endSecInput">结束秒（可选）</label>
          <input id="endSecInput" type="number" step="0.1" min="0" placeholder="如 12" />
        </div>
      </div>
      <div class="field">
        <label for="transcriptInput">参考台词（可留空，沙盒离线 Whisper 自动识别）</label>
        <textarea id="transcriptInput" placeholder="留空自动识别音频中的台词；若识别不准可手动填写后覆盖炼制"></textarea>
      </div>
      <button id="cloneBtn" class="btn" type="submit">开始炼制音色</button>
      <div id="cloneMsg" class="msg"></div>
    </form>
  </div>

  <div class="card">
    <div class="card-title">
      <span>已保存音色库（点击播放试听）</span>
      <span id="voicesCountHint" class="hint"></span>
    </div>
    <div id="ttsPreviewBar" class="hidden" style="margin-bottom:14px; background:var(--elevated); border-radius:10px; padding:12px;">
      <div class="row" style="margin-bottom:8px;">
        <div class="field" style="margin:0;">
          <label for="previewTextInput">Colab 在线实时合成试听文本（点下方各音色的「在线合成试听」）</label>
          <input id="previewTextInput" type="text" value="你好，这是使用该音色实时合成的语音试听效果。" />
        </div>
      </div>
      <div id="ttsPreviewPlayerWrap" class="hidden">
        <div id="ttsPreviewLabel" class="hint" style="margin-bottom:4px;"></div>
        <audio id="ttsPreviewAudio" controls></audio>
      </div>
    </div>
    <div id="voiceList"></div>
  </div>
</div>

<script>
const STORAGE_KEY = "drama3_studio_access_key";
let accessKey = localStorage.getItem(STORAGE_KEY) || "";
let isColabOnline = false;
let localPreviewURL = null;
let ttsPreviewURL = null;
let pollTimer = null;

function esc(s) {
  return String(s || "").replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}

function showMsg(id, text, isErr) {
  const el = document.getElementById(id);
  el.textContent = text;
  el.className = "msg " + (isErr ? "err" : "ok");
}

function clearMsg(id) {
  const el = document.getElementById(id);
  el.className = "msg";
  el.textContent = "";
}

async function apiFetch(path, opts = {}) {
  const headers = Object.assign({}, opts.headers || {}, { "X-Studio-Key": accessKey });
  const resp = await fetch(path, Object.assign({}, opts, { headers }));
  if (resp.status === 401) {
    logout("口令无效或已更改，请重新输入");
    throw new Error("口令无效");
  }
  return resp;
}

function copyText(text) {
  if (navigator.clipboard) {
    navigator.clipboard.writeText(text).then(() => alert("已复制：" + text)).catch(() => prompt("请手动复制：", text));
  } else {
    prompt("请手动复制：", text);
  }
}

function formatUptime(sec) {
  const s = Math.max(0, Math.floor(sec || 0));
  if (!s) return "未开机";
  const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60);
  return h > 0 ? `${h} 小时 ${m} 分钟` : `${m} 分钟 ${s % 60} 秒`;
}

function formatSize(bytes) {
  if (!bytes) return "0 KB";
  return bytes >= 1048576 ? (bytes / 1048576).toFixed(2) + " MB" : (bytes / 1024).toFixed(0) + " KB";
}

async function tryUnlock(key) {
  accessKey = key.trim();
  clearMsg("lockMsg");
  try {
    const r = await fetch("/studio-api/status", { headers: { "X-Studio-Key": accessKey } });
    if (r.status === 401) {
      showMsg("lockMsg", "口令不正确，请重试", true);
      return false;
    }
    if (!r.ok) {
      const t = await r.text();
      showMsg("lockMsg", "验证失败：" + t.slice(0, 120), true);
      return false;
    }
    localStorage.setItem(STORAGE_KEY, accessKey);
    document.getElementById("lockView").classList.add("hidden");
    document.getElementById("appView").classList.remove("hidden");
    document.getElementById("endpointText").textContent = "自建 TTS 接口地址：" + location.origin;
    const st = await r.json();
    renderStatus(st);
    await loadVoices();
    if (pollTimer) clearInterval(pollTimer);
    pollTimer = setInterval(refreshStatusOnly, 10000);
    return true;
  } catch (e) {
    showMsg("lockMsg", "网络错误：" + e.message, true);
    return false;
  }
}

function logout(tip) {
  if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
  localStorage.removeItem(STORAGE_KEY);
  accessKey = "";
  document.getElementById("appView").classList.add("hidden");
  document.getElementById("lockView").classList.remove("hidden");
  document.getElementById("keyInput").value = "";
  if (tip) showMsg("lockMsg", tip, true);
}

function renderStatus(st) {
  isColabOnline = !!st.online;
  const badge = document.getElementById("statusBadge");
  if (st.online) {
    badge.className = "badge online";
    badge.innerHTML = '<span class="dot"></span>Colab 已开机在线';
  } else if (st.power_state === "starting") {
    badge.className = "badge starting";
    badge.innerHTML = '<span class="dot"></span>正在开机中...';
  } else {
    badge.className = "badge offline";
    badge.innerHTML = '<span class="dot"></span>Colab 未开机';
  }
  document.getElementById("statGpu").textContent = st.online ? (st.gpu_name || "NVIDIA GPU") : "未运行";
  document.getElementById("statVram").textContent = (st.online && st.vram_total_mb > 0)
    ? `${st.vram_used_mb} / ${st.vram_total_mb} MB` : "-";
  document.getElementById("statUptime").textContent = st.online ? formatUptime(st.uptime_sec) : "未开机";
  document.getElementById("statVoices").textContent = `${st.saved_voices_count || 0} 个`;
  document.getElementById("statMessage").textContent = st.power_message || (st.online ? "TTS 推理服务在线可用。" : "当前处于关机省额度状态；你仍可提前上传炼制音色，下次开机自动加载。");
  document.getElementById("ttsPreviewBar").classList.toggle("hidden", !st.online);
}

async function refreshStatusOnly() {
  if (!accessKey) return;
  try {
    const r = await apiFetch("/studio-api/status");
    if (r.ok) renderStatus(await r.json());
  } catch (_) {}
}

async function loadVoices() {
  const r = await apiFetch("/studio-api/voices");
  const data = await r.json();
  const list = data.voices || [];
  document.getElementById("voicesCountHint").textContent = `共 ${list.length} 个音色`;
  const box = document.getElementById("voiceList");
  if (!list.length) {
    box.innerHTML = '<div class="hint" style="padding:14px 0;">暂无已保存音色，请在上方上传 MP3 炼制第一个音色。</div>';
    return;
  }
  box.innerHTML = list.map(v => {
    const vid = esc(v.voice_id);
    const audioUrl = `/studio-api/voices/${encodeURIComponent(v.voice_id)}/audio?key=${encodeURIComponent(accessKey)}&t=${Math.floor(v.updated_at || 0)}`;
    const ttsBtn = isColabOnline
      ? `<button class="btn btn-ghost" type="button" onclick="previewTTS('${vid}', this)">在线合成试听</button>`
      : "";
    return `
      <div class="voice-item">
        <div class="voice-head">
          <div>
            <span class="voice-id">${vid}</span>
            <span class="voice-meta" style="margin-left:8px;">${Number(v.duration_sec || 0).toFixed(1)}s · ${formatSize(v.size_bytes)}</span>
          </div>
          <div class="row">
            <button class="btn btn-ghost" type="button" onclick="copyText('${vid}')">复制 ID</button>
            ${ttsBtn}
            <button class="btn btn-danger" type="button" onclick="deleteVoice('${vid}')">删除</button>
          </div>
        </div>
        <div class="voice-transcript">${esc(v.transcript || "（无转写台词）")}</div>
        <audio controls preload="none" src="${audioUrl}"></audio>
      </div>
    `;
  }).join("");
}

async function refreshAll() {
  await refreshStatusOnly();
  await loadVoices();
}

async function deleteVoice(vid) {
  if (!confirm(`确定删除音色「${vid}」吗？删除后将无法恢复。`)) return;
  try {
    const r = await apiFetch(`/studio-api/voices/${encodeURIComponent(vid)}`, { method: "DELETE" });
    if (!r.ok) throw new Error(await r.text());
    await refreshAll();
  } catch (e) {
    alert("删除失败：" + e.message);
  }
}

async function previewTTS(vid, btn) {
  const text = (document.getElementById("previewTextInput").value || "").trim();
  if (!text) return alert("请输入试听文本");
  const old = btn.textContent;
  btn.disabled = true;
  btn.textContent = "合成中...";
  try {
    const r = await apiFetch("/studio-api/tts-preview", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ voice_id: vid, text }),
    });
    if (!r.ok) {
      const errTxt = await r.text();
      throw new Error(errTxt.slice(0, 200));
    }
    const blob = await r.blob();
    if (ttsPreviewURL) URL.revokeObjectURL(ttsPreviewURL);
    ttsPreviewURL = URL.createObjectURL(blob);
    const wrap = document.getElementById("ttsPreviewPlayerWrap");
    const audio = document.getElementById("ttsPreviewAudio");
    document.getElementById("ttsPreviewLabel").textContent = `当前实时合成试听：${vid}`;
    wrap.classList.remove("hidden");
    audio.src = ttsPreviewURL;
    audio.play().catch(() => {});
  } catch (e) {
    alert("合成试听失败：" + e.message);
  } finally {
    btn.disabled = false;
    btn.textContent = old;
  }
}

document.getElementById("unlockForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  await tryUnlock(document.getElementById("keyInput").value);
});

const fileInput = document.getElementById("audioFile");
const fileDrop = document.getElementById("fileDrop");
function handleSelectedFile(file) {
  if (!file) return;
  document.getElementById("fileLabel").textContent = `已选择：${file.name} (${formatSize(file.size)})`;
  if (localPreviewURL) URL.revokeObjectURL(localPreviewURL);
  localPreviewURL = URL.createObjectURL(file);
  const audio = document.getElementById("localPreviewAudio");
  audio.src = localPreviewURL;
  document.getElementById("localPreviewWrap").classList.remove("hidden");
}
fileInput.addEventListener("change", () => handleSelectedFile(fileInput.files[0]));
fileDrop.addEventListener("dragover", (e) => { e.preventDefault(); fileDrop.classList.add("drag"); });
fileDrop.addEventListener("dragleave", () => fileDrop.classList.remove("drag"));
fileDrop.addEventListener("drop", (e) => {
  e.preventDefault(); fileDrop.classList.remove("drag");
  if (e.dataTransfer.files && e.dataTransfer.files[0]) {
    fileInput.files = e.dataTransfer.files;
    handleSelectedFile(e.dataTransfer.files[0]);
  }
});

document.getElementById("cloneForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  clearMsg("cloneMsg");
  const file = fileInput.files[0];
  if (!file) return showMsg("cloneMsg", "请先选择要上传的 MP3 / WAV 音频文件", true);
  const vid = document.getElementById("voiceIdInput").value.trim();
  if (!vid) return showMsg("cloneMsg", "请填写音色 ID", true);

  const btn = document.getElementById("cloneBtn");
  btn.disabled = true;
  btn.textContent = "正在裁剪与离线识别台词，请稍候...";
  try {
    const fd = new FormData();
    fd.append("file", file, file.name);
    const params = new URLSearchParams({ voice_id: vid });
    const tr = document.getElementById("transcriptInput").value.trim();
    const s = document.getElementById("startSecInput").value.trim();
    const en = document.getElementById("endSecInput").value.trim();
    if (tr) params.set("transcript", tr);
    if (s) params.set("start_sec", s);
    if (en) params.set("end_sec", en);

    const r = await apiFetch("/studio-api/voices/clone?" + params.toString(), {
      method: "POST",
      body: fd,
    });
    const text = await r.text();
    let data = {};
    try { data = JSON.parse(text); } catch (_) {}
    if (!r.ok) throw new Error(data.detail || text.slice(0, 200));

    showMsg("cloneMsg", data.message || `音色「${vid}」炼制成功！`, false);
    document.getElementById("voiceIdInput").value = "";
    document.getElementById("transcriptInput").value = "";
    document.getElementById("startSecInput").value = "";
    document.getElementById("endSecInput").value = "";
    await refreshAll();
  } catch (err) {
    showMsg("cloneMsg", "炼制失败：" + err.message, true);
  } finally {
    btn.disabled = false;
    btn.textContent = "开始炼制音色";
  }
});

if (accessKey) {
  tryUnlock(accessKey);
}
</script>
</body>
</html>
"""


def create_tts_studio_app(colab_ctrl: ColabController) -> FastAPI:
    """构建专用于 tts.nailong.win 的独立网页工坊 + Drama 3 推理安全反代应用。"""
    studio = FastAPI(title="Drama 3 TTS Studio", docs_url=None, redoc_url=None, openapi_url=None)

    def _expected_key() -> str:
        return (colab_ctrl.tts_api_key or "").strip()

    async def verify_studio_key(
        request: Request,
        key: str | None = Query(default=None),
    ) -> None:
        expected = _expected_key()
        if not expected:
            raise HTTPException(status_code=503, detail="服务端尚未配置访问口令（Drama 3 API Key）")
        supplied = (request.headers.get("x-studio-key") or "").strip()
        if not supplied:
            auth = request.headers.get("authorization") or ""
            if auth.lower().startswith("bearer "):
                supplied = auth[7:].strip()
        if not supplied and key:
            supplied = key.strip()
        if not supplied or not hmac.compare_digest(supplied, expected):
            raise HTTPException(status_code=401, detail="访问口令无效")

    @studio.get("/", response_class=HTMLResponse)
    async def index_page() -> HTMLResponse:
        return HTMLResponse(
            STUDIO_HTML,
            headers={
                "Cache-Control": "no-store",
                "X-Content-Type-Options": "nosniff",
                "Referrer-Policy": "no-referrer",
            },
        )

    @studio.get("/studio-api/status", dependencies=[Depends(verify_studio_key)])
    async def studio_status() -> dict[str, Any]:
        """只读检查 Colab 是否开机（纯探测沙盒内网 18090 + 内存状态，不访问 Google、不开放开关机）。"""
        st = await colab_ctrl.get_status()
        saved = colab_ctrl.list_custom_voices()
        return {
            "online": bool(st.get("online")),
            "power_state": st.get("power_state", "idle"),
            "power_message": st.get("power_message", ""),
            "gpu_name": st.get("gpu_name", ""),
            "vram_used_mb": st.get("vram_used_mb", 0),
            "vram_total_mb": st.get("vram_total_mb", 0),
            "uptime_sec": st.get("uptime_sec", 0.0),
            "online_voices": st.get("voices") or [],
            "saved_voices_count": len(saved),
        }

    @studio.get("/studio-api/voices", dependencies=[Depends(verify_studio_key)])
    async def studio_list_voices() -> dict[str, Any]:
        return {"voices": colab_ctrl.list_custom_voices()}

    @studio.get("/studio-api/voices/{voice_id}/audio", dependencies=[Depends(verify_studio_key)])
    async def studio_voice_audio(voice_id: str) -> FileResponse:
        try:
            fp = colab_ctrl.get_custom_voice_audio_path(voice_id)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        if fp is None or not fp.is_file():
            raise HTTPException(status_code=404, detail=f"未找到音色「{voice_id}」的音频文件")
        media = "audio/wav" if fp.suffix.lower() == ".wav" else "audio/mpeg"
        return FileResponse(str(fp), media_type=media, filename=fp.name)

    @studio.post("/studio-api/voices/clone", dependencies=[Depends(verify_studio_key)])
    async def studio_clone_voice(
        voice_id: str = Query(..., description="自定义音色 ID"),
        transcript: str = Query(default="", description="可选参考台词，留空离线自动识别"),
        start_sec: float | None = Query(default=None, description="可选截取起始秒数"),
        end_sec: float | None = Query(default=None, description="可选截取结束秒数"),
        file: UploadFile = File(...),
    ) -> dict[str, Any]:
        raw = await file.read()
        if not raw:
            raise HTTPException(status_code=400, detail="上传的音频文件为空")
        if len(raw) > 80 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="单个参考音频不能超过 80MB")
        try:
            return await colab_ctrl.clone_voice(
                voice_id=voice_id,
                filename=file.filename or "voice.mp3",
                raw_bytes=raw,
                transcript=transcript,
                start_sec=start_sec,
                end_sec=end_sec,
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            raise HTTPException(status_code=500, detail=f"炼制音色失败：{exc}") from exc

    @studio.delete("/studio-api/voices/{voice_id}", dependencies=[Depends(verify_studio_key)])
    async def studio_delete_voice(voice_id: str) -> dict[str, Any]:
        try:
            return await colab_ctrl.delete_custom_voice(voice_id)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @studio.post("/studio-api/tts-preview", dependencies=[Depends(verify_studio_key)])
    async def studio_tts_preview(req: TTSPreviewReq) -> Response:
        """Colab 在线时，用指定音色通过沙盒内网 18090 合成一句试听音频（绝不透传访客 IP）。"""
        base = colab_ctrl.tts_base_url
        if not base:
            raise HTTPException(status_code=503, detail="未配置 Drama 3 上游地址")
        text = (req.text or "").strip()
        if not text:
            raise HTTPException(status_code=400, detail="试听文本不能为空")
        payload: dict[str, Any] = {
            "text": text[:200],
            "format": "mp3",
            "streaming": False,
            "prosody": {"speed": max(0.5, min(2.0, float(req.speed or 1.0)))},
        }
        if req.voice_id.strip():
            payload["reference_id"] = req.voice_id.strip()
        headers = {"Content-Type": "application/json"}
        if colab_ctrl.tts_api_key:
            headers["Authorization"] = f"Bearer {colab_ctrl.tts_api_key}"
        try:
            async with httpx.AsyncClient(
                timeout=httpx.Timeout(connect=10.0, read=60.0, write=15.0, pool=10.0),
                limits=httpx.Limits(max_keepalive_connections=0),
            ) as client:
                r = await client.post(f"{base}/v1/tts", headers=headers, json=payload)
        except Exception:
            raise HTTPException(status_code=503, detail="Colab TTS 当前未开机或未响应")
        if r.status_code != 200:
            raise HTTPException(status_code=r.status_code, detail=r.text[:240])
        return Response(content=r.content, media_type=r.headers.get("content-type", "audio/mpeg"))

    # 明确拦截高危宿主机运维与关机接口，公网域名永远返回 403
    @studio.api_route("/v1/admin/reload-server", methods=["GET", "POST", "PUT", "DELETE", "PATCH"])
    @studio.api_route("/v1/admin/logs", methods=["GET", "POST", "PUT", "DELETE", "PATCH"])
    @studio.api_route("/v1/admin/config", methods=["GET", "POST", "PUT", "DELETE", "PATCH"])
    @studio.api_route("/v1/admin/queue/clear", methods=["GET", "POST", "PUT", "DELETE", "PATCH"])
    @studio.api_route("/v1/admin/cache/clear", methods=["GET", "POST", "PUT", "DELETE", "PATCH"])
    @studio.api_route("/v1/admin/cache/warmup", methods=["GET", "POST", "PUT", "DELETE", "PATCH"])
    @studio.api_route("/v1/admin/status", methods=["GET", "POST", "PUT", "DELETE", "PATCH"])
    @studio.api_route("/v1/admin/shutdown", methods=["GET", "POST", "PUT", "DELETE", "PATCH"])
    @studio.api_route("/v1/admin/voices/reload", methods=["GET", "POST", "PUT", "DELETE", "PATCH"])
    async def block_high_risk_admin_routes() -> JSONResponse:
        return JSONResponse(status_code=403, content={"detail": "高危宿主机运维与关机接口已禁用"})

    async def _proxy_to_drama3(
        request: Request,
        upstream_path: str,
        *,
        trigger_backup_on_success: bool = False,
        read_timeout: float = 120.0,
    ) -> Response:
        """白名单透明反代至沙盒内网 Drama 3（127.0.0.1:18090），强制剥离全部访客 IP 请求头。"""
        base = colab_ctrl.tts_base_url
        if not base:
            return JSONResponse(status_code=503, content={"detail": "TTS 服务尚未配置"})
        target_url = f"{base}/{upstream_path.lstrip('/')}"
        if request.url.query:
            target_url += f"?{request.url.query}"

        fwd_headers = {
            k: v for k, v in request.headers.items() if k.lower() not in _STRIP_REQUEST_HEADERS
        }
        body = await request.body()
        try:
            async with httpx.AsyncClient(
                timeout=httpx.Timeout(connect=10.0, read=read_timeout, write=60.0, pool=10.0),
                limits=httpx.Limits(max_keepalive_connections=0),
            ) as client:
                upstream = await client.request(
                    method=request.method,
                    url=target_url,
                    headers=fwd_headers,
                    content=body if body else None,
                )
        except Exception:
            return JSONResponse(
                status_code=503,
                content={"detail": "Colab TTS 当前未开机，请稍后再试"},
            )

        if trigger_backup_on_success and 200 <= upstream.status_code < 300:
            if hasattr(colab_ctrl, "schedule_backup_from_colab"):
                colab_ctrl.schedule_backup_from_colab()

        resp_headers = {
            k: v for k, v in upstream.headers.items() if k.lower() not in _STRIP_RESPONSE_HEADERS
        }
        return Response(
            content=upstream.content,
            status_code=upstream.status_code,
            headers=resp_headers,
            media_type=upstream.headers.get("content-type"),
        )

    # 放开 /admin 控制台网页（内部前端已适配 403 隐藏监控与日志页）
    @studio.get("/admin")
    @studio.get("/admin/")
    async def proxy_admin_console(request: Request) -> Response:
        return await _proxy_to_drama3(request, request.url.path)

    # 放开多用户 API Key 管理与角色自检接口
    @studio.get("/v1/auth/me")
    @studio.api_route("/v1/admin/keys", methods=["GET", "POST"])
    async def proxy_auth_and_keys(request: Request) -> Response:
        return await _proxy_to_drama3(
            request,
            request.url.path,
            trigger_backup_on_success=(request.method != "GET"),
        )

    @studio.api_route("/v1/admin/keys/{key_id}", methods=["PATCH", "DELETE"])
    async def proxy_key_item(request: Request, key_id: str) -> Response:
        del key_id
        return await _proxy_to_drama3(request, request.url.path, trigger_backup_on_success=True)

    # 放开三层声音库与纯内存克隆业务接口（仅限 voice_dir 数据目录读写）
    @studio.get("/v1/voices/library")
    @studio.get("/v1/admin/voices/temp")
    async def proxy_voice_library_read(request: Request) -> Response:
        return await _proxy_to_drama3(request, request.url.path)

    @studio.post("/v1/voices/private")
    @studio.post("/v1/voices/submit-public")
    @studio.post("/v1/voices/sync-public")
    async def proxy_voice_library_write(request: Request) -> Response:
        return await _proxy_to_drama3(
            request,
            request.url.path,
            trigger_backup_on_success=True,
            read_timeout=240.0,
        )

    @studio.delete("/v1/voices/private/{voice_id}")
    async def proxy_voice_private_delete(request: Request, voice_id: str) -> Response:
        del voice_id
        return await _proxy_to_drama3(request, request.url.path, trigger_backup_on_success=True)

    @studio.post("/v1/admin/voices/clone-temp")
    async def proxy_voice_temp_clone(request: Request) -> Response:
        return await _proxy_to_drama3(request, request.url.path, read_timeout=180.0)

    @studio.delete("/v1/admin/voices/temp/{voice_id}")
    async def proxy_voice_temp_delete(request: Request, voice_id: str) -> Response:
        del voice_id
        return await _proxy_to_drama3(request, request.url.path)

    @studio.post("/v1/admin/voices/pending/{voice_id}/approve")
    @studio.delete("/v1/admin/voices/pending/{voice_id}")
    async def proxy_voice_pending_review(request: Request, voice_id: str) -> Response:
        del voice_id
        return await _proxy_to_drama3(
            request,
            request.url.path,
            trigger_backup_on_success=True,
            read_timeout=180.0,
        )

    # 推理接口白名单反代（兼容 Fish Studio / OpenAI / 酒馆 / NovelAGY App 自建接口）
    @studio.api_route("/v1/tts", methods=["POST"])
    @studio.api_route("/v1/tts/clone", methods=["POST"])
    @studio.api_route("/v1/audio/speech", methods=["POST"])
    @studio.api_route("/v1/health", methods=["GET"])
    @studio.api_route("/v1/voices", methods=["GET"])
    @studio.api_route("/voices", methods=["GET"])
    @studio.api_route("/v1/models", methods=["GET"])
    @studio.api_route("/v1/references/list", methods=["GET"])
    @studio.api_route("/model", methods=["GET"])
    @studio.api_route("/v1/model", methods=["GET"])
    async def proxy_exact_routes(request: Request) -> Response:
        return await _proxy_to_drama3(request, request.url.path)

    @studio.get("/model/{model_id}")
    @studio.get("/v1/model/{model_id}")
    async def proxy_model_detail(request: Request, model_id: str) -> Response:
        del model_id
        return await _proxy_to_drama3(request, request.url.path)

    return studio
