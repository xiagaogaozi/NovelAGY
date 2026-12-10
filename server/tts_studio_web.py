"""独立的 Drama 3 TTS 账号分权门户与安全推理网关（供 Cloudflare Tunnel / https://tts.nailong.win 挂载）。

核心安全与分权架构：
1. 统一账号密码登录入口（/）：禁止自助注册，仅管理员可在管理页给朋友开号；
   - 管理员账号登录 -> 管理视图（用户管理、全站 Key 管理、公共库投稿审核、全站声音库与直传公共库、Colab 只读状态）；
   - 普通用户账号登录 -> 用户视图（自助创建/管理个人专属 tts_only API Key、查看 Fish & OpenAI 双兼容接口地址、
     浏览试听公共库与个人私有音色、上传 MP3 炼制私有音色或投稿公共库、Colab 只读状态）。
2. 凭证完全隔离：网页登录密码、底层 Drama 3 admin_key、每个用户的个人 TTS API Key 彼此独立；
   普通用户拿不到 admin_key，永远无法进入管理页或 /admin 后台，也看不到其他用户的 Key 和私有音色。
3. 宿主机安全与隐私红线：
   - 高危运维与关机接口一律强制返回 403；
   - 转发至 Colab 推理服务时强制剥离全部访客 IP 请求头（CF-Connecting-IP / X-Forwarded-For 等）；
   - 所有对 Google 的控制均仅由家宽沙盒发起，Google 永远看不到访客 IP。
"""
from __future__ import annotations

import asyncio
import base64
import hmac
import json
import os
import re
import secrets
import shutil
import time
from pathlib import Path
from typing import Any

import httpx
from fastapi import Depends, FastAPI, File, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, Response
from pydantic import BaseModel

from colab_controller import ColabController
from studio_auth import StudioUserStore

_VOICE_ID_RE = re.compile(r"^[a-zA-Z0-9_-]{1,48}$")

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


class LoginReq(BaseModel):
    username: str
    password: str


class ChangePasswordReq(BaseModel):
    old_password: str
    new_password: str


class CreateUserReq(BaseModel):
    username: str
    password: str
    display_name: str = ""
    can_upload_voice: bool = True
    max_keys: int = 5


class UpdateUserReq(BaseModel):
    display_name: str | None = None
    enabled: bool | None = None
    can_upload_voice: bool | None = None
    max_keys: int | None = None
    new_password: str | None = None


class CreateKeyReq(BaseModel):
    name: str
    role: str = "tts_only"
    owner_username: str | None = None


class UpdateKeyReq(BaseModel):
    name: str | None = None
    enabled: bool | None = None


class TTSPreviewReq(BaseModel):
    voice_id: str = ""
    text: str = "你好，这是 Drama 3 语音引擎在线合成试听。"
    speed: float = 1.0


class SubmitPublicReq(BaseModel):
    display_name: str = ""
    note: str = ""


class RenameVoiceReq(BaseModel):
    new_voice_id: str | None = None
    display_name: str | None = None


class CommitRefinedVoiceReq(BaseModel):
    refine_id: str
    voice_id: str
    display_name: str = ""
    target: str = "public_direct"
    transcript: str = ""


PORTAL_HTML = """<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
<title>Drama 3 TTS 门户控制台</title>
<style>
  :root {
    --bg: #0c0d10;
    --surface: #15161b;
    --elevated: #1e2028;
    --border: #2a2d38;
    --text: #f3f4f6;
    --muted: #9ca3af;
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
    line-height: 1.5; -webkit-font-smoothing: antialiased;
  }
  .wrap { max-width: 980px; margin: 0 auto; padding: 18px 16px 64px; }
  .hidden { display: none !important; }
  .header {
    display: flex; align-items: center; justify-content: space-between; gap: 12px; flex-wrap: wrap;
    margin-bottom: 16px;
  }
  .brand { display: flex; align-items: center; gap: 11px; }
  .logo {
    width: 38px; height: 38px; border-radius: 11px;
    background: linear-gradient(135deg, #3b82f6, #8b5cf6);
    display: flex; align-items: center; justify-content: center;
    font-weight: 800; font-size: 15px; color: #fff;
  }
  .brand h1 { margin: 0; font-size: 18px; font-weight: 700; }
  .brand p { margin: 0; font-size: 12px; color: var(--muted); }
  .card {
    background: var(--surface); border: 1px solid var(--border);
    border-radius: var(--radius); padding: 18px; margin-bottom: 16px;
  }
  .card-title {
    display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap;
    margin: 0 0 14px; font-size: 15px; font-weight: 600;
  }
  .tabs { display: flex; gap: 8px; flex-wrap: wrap; margin-bottom: 16px; }
  .tab {
    border: 1px solid var(--border); background: var(--surface); color: var(--muted);
    padding: 8px 14px; border-radius: 10px; font-size: 13px; font-weight: 600; cursor: pointer;
  }
  .tab.active { background: var(--accent); border-color: var(--accent); color: #fff; }
  .badge {
    display: inline-flex; align-items: center; gap: 6px;
    padding: 3px 10px; border-radius: 999px; font-size: 12px; font-weight: 600;
    background: var(--elevated); color: var(--muted);
  }
  .badge.online { background: rgba(34,197,94,0.16); color: #4ade80; }
  .badge.starting { background: rgba(245,158,11,0.16); color: #fbbf24; }
  .badge.offline { background: rgba(148,163,184,0.15); color: #a1a1aa; }
  .badge.admin { background: rgba(139,92,246,0.18); color: #c4b5fd; }
  .badge.user { background: rgba(59,130,246,0.16); color: #93c5fd; }
  .dot { width: 7px; height: 7px; border-radius: 50%; background: currentColor; }
  .grid-2 { display: grid; grid-template-columns: repeat(auto-fit, minmax(280px, 1fr)); gap: 12px; }
  .grid-stats { display: grid; grid-template-columns: repeat(auto-fit, minmax(150px, 1fr)); gap: 10px; }
  .stat { background: var(--elevated); border-radius: 10px; padding: 10px 12px; }
  .stat .k { font-size: 11px; color: var(--muted); }
  .stat .v { font-size: 14px; font-weight: 600; margin-top: 2px; }
  .endpoint-card {
    background: var(--elevated); border: 1px solid var(--border); border-radius: 12px; padding: 12px 14px;
  }
  .endpoint-card h3 { margin: 0 0 8px; font-size: 13px; font-weight: 700; color: #e2e8f0; }
  .ep-row {
    display: flex; align-items: center; justify-content: space-between; gap: 8px;
    background: rgba(0,0,0,0.28); border-radius: 8px; padding: 7px 10px; margin-bottom: 6px;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; color: #cbd5e1;
    word-break: break-all;
  }
  .row { display: flex; gap: 10px; flex-wrap: wrap; align-items: center; }
  .field { display: flex; flex-direction: column; gap: 6px; margin-bottom: 12px; flex: 1; min-width: 140px; }
  label { font-size: 12px; color: var(--muted); font-weight: 500; }
  input[type="text"], input[type="password"], input[type="number"], select, textarea {
    width: 100%; background: var(--elevated); color: var(--text);
    border: 1px solid var(--border); border-radius: 10px;
    padding: 10px 12px; font-size: 14px; outline: none;
  }
  input:focus, select:focus, textarea:focus { border-color: var(--accent); }
  textarea { resize: vertical; min-height: 60px; font-family: inherit; }
  .btn {
    display: inline-flex; align-items: center; justify-content: center; gap: 6px;
    border: none; border-radius: 9px; padding: 9px 15px;
    font-size: 13px; font-weight: 600; cursor: pointer;
    background: var(--accent); color: #fff; text-decoration: none;
  }
  .btn:hover { background: var(--accent-hover); }
  .btn:disabled { opacity: 0.5; cursor: not-allowed; }
  .btn-ghost { background: var(--elevated); color: var(--text); border: 1px solid var(--border); padding: 6px 11px; font-size: 12px; }
  .btn-ghost:hover { background: #292c37; }
  .btn-ok { background: rgba(34,197,94,0.18); color: #4ade80; border: 1px solid rgba(34,197,94,0.35); padding: 6px 11px; font-size: 12px; }
  .btn-danger { background: rgba(239,68,68,0.16); color: #f87171; border: 1px solid rgba(239,68,68,0.3); padding: 6px 11px; font-size: 12px; }
  .hint { font-size: 12px; color: var(--muted); }
  .msg { padding: 10px 12px; border-radius: 10px; font-size: 13px; margin-top: 10px; display: none; word-break: break-word; }
  .msg.ok { display: block; background: rgba(34,197,94,0.14); color: #86efac; border: 1px solid rgba(34,197,94,0.3); }
  .msg.err { display: block; background: rgba(239,68,68,0.14); color: #fca5a5; border: 1px solid rgba(239,68,68,0.3); }
  .key-reveal {
    margin-top: 12px; padding: 12px; border-radius: 10px;
    background: rgba(34,197,94,0.12); border: 1px solid rgba(34,197,94,0.35);
  }
  .key-code {
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 13px;
    color: #bbf7d0; word-break: break-all; margin: 6px 0;
  }
  .item-box {
    background: var(--elevated); border: 1px solid var(--border);
    border-radius: 12px; padding: 12px 14px; margin-bottom: 10px;
  }
  .item-head {
    display: flex; align-items: center; justify-content: space-between; gap: 8px; flex-wrap: wrap;
    margin-bottom: 6px;
  }
  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
  .transcript {
    font-size: 12.5px; color: #d1d5db; background: rgba(0,0,0,0.24);
    border-radius: 8px; padding: 7px 10px; margin: 6px 0 8px; word-break: break-word;
  }
  audio { width: 100%; height: 34px; border-radius: 8px; }
  .file-drop {
    border: 1.5px dashed var(--border); border-radius: 12px; padding: 18px 16px;
    text-align: center; cursor: pointer; background: rgba(255,255,255,0.015); margin-bottom: 12px;
    transition: border-color 0.15s, background 0.15s;
  }
  .file-drop:hover, .file-drop.dragover {
    border-color: var(--accent); background: rgba(59,130,246,0.12);
  }
  .dual-range-box {
    background: var(--elevated); border: 1px solid var(--border); border-radius: 10px;
    padding: 12px 14px; margin-bottom: 12px;
  }
  .dual-range-head {
    display: flex; align-items: center; justify-content: space-between; gap: 8px;
    flex-wrap: wrap; font-size: 12.5px; margin-bottom: 10px;
  }
  .dual-range {
    position: relative; height: 28px; display: flex; align-items: center; user-select: none;
  }
  .dual-track {
    position: absolute; left: 0; right: 0; height: 6px; border-radius: 999px;
    background: rgba(148,163,184,0.22); pointer-events: none;
  }
  .dual-fill {
    position: absolute; height: 6px; border-radius: 999px;
    background: linear-gradient(90deg, #3b82f6, #60a5fa); pointer-events: none;
  }
  .dual-range input[type="range"] {
    position: absolute; left: 0; right: 0; width: 100%; margin: 0;
    appearance: none; -webkit-appearance: none; background: transparent;
    pointer-events: none; height: 28px; padding: 0; border: none;
  }
  .dual-range input[type="range"]::-webkit-slider-thumb {
    -webkit-appearance: none; appearance: none;
    width: 18px; height: 18px; border-radius: 50%;
    background: #fff; border: 2.5px solid var(--accent);
    box-shadow: 0 1px 4px rgba(0,0,0,0.45); cursor: grab; pointer-events: auto;
  }
  .dual-range input[type="range"]::-moz-range-thumb {
    width: 18px; height: 18px; border-radius: 50%;
    background: #fff; border: 2.5px solid var(--accent);
    box-shadow: 0 1px 4px rgba(0,0,0,0.45); cursor: grab; pointer-events: auto;
  }
  .step-panel {
    border: 1px solid var(--border); border-radius: 12px; padding: 14px;
    background: rgba(255,255,255,0.015); margin-top: 12px;
  }
  .step-panel.step-ready {
    border-color: rgba(34,197,94,0.45); background: rgba(34,197,94,0.06);
  }
  .step-header {
    display: flex; align-items: center; justify-content: space-between; gap: 8px;
    flex-wrap: wrap; margin-bottom: 10px; font-size: 13.5px; font-weight: 600;
  }
  .chk-row {
    display: inline-flex; align-items: center; gap: 8px; cursor: pointer;
    font-size: 13px; color: var(--text); user-select: none;
  }
  .chk-row input[type="checkbox"] { width: 16px; height: 16px; accent-color: var(--accent); cursor: pointer; }
  .login-wrap { min-height: 100vh; display: flex; align-items: center; justify-content: center; padding: 20px; }
  .login-card { width: 100%; max-width: 400px; }
  .table-wrap { overflow-x: auto; }
  table { width: 100%; border-collapse: collapse; font-size: 13px; }
  th, td { text-align: left; padding: 10px 8px; border-bottom: 1px solid var(--border); }
  th { color: var(--muted); font-weight: 600; font-size: 12px; }
  .modal-mask {
    position: fixed; inset: 0; background: rgba(0,0,0,0.65);
    display: flex; align-items: center; justify-content: center; padding: 16px; z-index: 99;
  }
  .modal-card { width: 100%; max-width: 380px; }
</style>
</head>
<body>

<div id="loginView" class="login-wrap">
  <div class="card login-card">
    <div class="brand" style="margin-bottom:18px;">
      <div class="logo">D3</div>
      <div>
        <h1>Drama 3 TTS 门户</h1>
        <p>请使用管理员或已开通的个人账号登录</p>
      </div>
    </div>
    <form id="loginForm">
      <div class="field">
        <label for="loginUser">账号</label>
        <input id="loginUser" type="text" placeholder="输入用户名" autocomplete="username" required />
      </div>
      <div class="field">
        <label for="loginPass">密码</label>
        <input id="loginPass" type="password" placeholder="输入密码" autocomplete="current-password" required />
      </div>
      <button id="loginBtn" class="btn" type="submit" style="width:100%;">登录</button>
      <div id="loginMsg" class="msg"></div>
    </form>
    <p class="hint" style="margin:14px 0 0; text-align:center;">
      本站不开放自助注册，账号由管理员统一发放。
    </p>
  </div>
</div>

<div id="appView" class="wrap hidden">
  <div class="header">
    <div class="brand">
      <div class="logo">D3</div>
      <div>
        <div class="row" style="gap:8px;">
          <h1 id="headerTitle">Drama 3 TTS</h1>
          <span id="roleBadge" class="badge user">用户</span>
        </div>
        <p id="headerSub">个人 API Key · 声音库管理 · 在线试听</p>
      </div>
    </div>
    <div class="row">
      <span id="statusBadge" class="badge offline"><span class="dot"></span>检测中...</span>
      <button class="btn btn-ghost" type="button" onclick="refreshAll()">刷新</button>
      <button class="btn btn-ghost" type="button" onclick="openPwdModal()">修改密码</button>
      <button class="btn btn-ghost" type="button" onclick="logout()">退出登录</button>
    </div>
  </div>

  <div class="tabs" id="navTabs">
    <button class="tab active" data-tab="overview" onclick="switchTab('overview')">接入与 API Key</button>
    <button class="tab" data-tab="voices" onclick="switchTab('voices')">声音库与上传</button>
    <button class="tab hidden" id="tabBtnPending" data-tab="pending" onclick="switchTab('pending')">公共库审核 <span id="pendingCountTag"></span></button>
    <button class="tab hidden" id="tabBtnUsers" data-tab="users" onclick="switchTab('users')">用户管理（管理员）</button>
  </div>

  <!-- TAB 1: 接入地址 + Colab 只读状态 + API Key 自助管理 -->
  <section id="panel-overview">
    <div class="card">
      <div class="card-title">
        <span>TTS 接口接入地址（同时兼容 Fish Studio 与 OpenAI）</span>
        <span id="colabMetaHint" class="hint"></span>
      </div>
      <div class="grid-2">
        <div class="endpoint-card">
          <h3>Fish Studio 兼容接口（NovelAGY / Fish 客户端 · CF 直连）</h3>
          <div class="ep-row">
            <span id="epFishBase"></span>
            <button class="btn btn-ghost" type="button" onclick="copyText(TTS_ORIGIN)">复制</button>
          </div>
          <div class="ep-row">
            <span id="epFishTts"></span>
            <button class="btn btn-ghost" type="button" onclick="copyText(TTS_ORIGIN + '/v1/tts')">复制</button>
          </div>
          <div class="hint">鉴权头：<span class="mono">Authorization: Bearer &lt;你的API Key&gt;</span>；参数 <span class="mono">reference_id</span> 填音色 ID。</div>
        </div>
        <div class="endpoint-card">
          <h3>OpenAI 兼容接口（SillyTavern 酒馆 / 通用客户端 · CF 直连）</h3>
          <div class="ep-row">
            <span id="epOpenaiBase"></span>
            <button class="btn btn-ghost" type="button" onclick="copyText(TTS_ORIGIN + '/v1')">复制</button>
          </div>
          <div class="ep-row">
            <span id="epOpenaiSpeech"></span>
            <button class="btn btn-ghost" type="button" onclick="copyText(TTS_ORIGIN + '/v1/audio/speech')">复制</button>
          </div>
          <div class="hint">鉴权头：<span class="mono">Authorization: Bearer &lt;你的API Key&gt;</span>；参数 <span class="mono">voice</span> 填音色 ID。</div>
        </div>
      </div>
      <div class="grid-stats" style="margin-top:12px;">
        <div class="stat"><div class="k">Colab 服务状态（只读）</div><div id="statOnline" class="v">-</div></div>
        <div class="stat"><div class="k">GPU 型号</div><div id="statGpu" class="v">-</div></div>
        <div class="stat"><div class="k">显存占用</div><div id="statVram" class="v">-</div></div>
        <div class="stat"><div class="k">已加载音色</div><div id="statVoiceCount" class="v">-</div></div>
      </div>
    </div>

    <div class="card">
      <div class="card-title">
        <span id="keysCardTitle">我的 API Key（自助创建与管理）</span>
        <span id="keysLimitHint" class="hint"></span>
      </div>
      <form id="createKeyForm" class="row" style="align-items:flex-end;">
        <div class="field" style="flex:2; margin-bottom:0;">
          <label for="newKeyName">Key 备注名</label>
          <input id="newKeyName" type="text" placeholder="例如：我的手机 / 酒馆专用" required />
        </div>
        <div id="adminKeyRoleWrap" class="field hidden" style="flex:1; margin-bottom:0;">
          <label for="newKeyRole">权限角色（管理员可选）</label>
          <select id="newKeyRole">
            <option value="tts_only">仅限 TTS (tts_only)</option>
            <option value="voice_upload">TTS + 声音上传 (voice_upload)</option>
          </select>
        </div>
        <button id="createKeyBtn" class="btn" type="submit">生成新 Key</button>
      </form>
      <div id="newKeyReveal" class="key-reveal hidden">
        <div style="font-size:13px; font-weight:600; color:#86efac;">新 API Key 已生成（明文仅显示本次，请立即复制保存）：</div>
        <div id="newKeyPlain" class="key-code"></div>
        <button class="btn btn-ok" type="button" onclick="copyText(document.getElementById('newKeyPlain').textContent)">复制 API Key</button>
      </div>
      <div id="keyMsg" class="msg"></div>
      <div class="table-wrap" style="margin-top:14px;">
        <table>
          <thead>
            <tr>
              <th>备注名称</th>
              <th>Key 预览</th>
              <th>角色</th>
              <th id="thKeyOwner" class="hidden">归属账号</th>
              <th>调用次数</th>
              <th>状态</th>
              <th>操作</th>
            </tr>
          </thead>
          <tbody id="keysTbody"></tbody>
        </table>
      </div>
    </div>
  </section>

  <!-- TAB 2: 声音库 + 上传炼音色 + 试听 -->
  <section id="panel-voices" class="hidden">
    <div id="uploadVoiceCard" class="card">
      <div class="card-title">
        <span>上传音频炼制音色（先去背景音试听纯干声 → 确认后再入库）</span>
        <span class="hint">支持拖拽 MP3 / WAV / M4A，UVR5 自动去背景音 + 离线 Whisper 识别台词</span>
      </div>
      <form id="uploadVoiceForm">
        <div id="voiceDropZone" class="file-drop" onclick="document.getElementById('voiceFile').click()">
          <div id="voiceFileLabel" style="font-weight:600;">点击选择或直接拖拽 MP3 / WAV / M4A 音频到这里</div>
          <div class="hint" style="margin-top:4px;">支持拖拽上传 · 建议截取 6 ~ 20 秒清晰人声（单段上限 22 秒）</div>
          <input id="voiceFile" type="file" accept=".mp3,.wav,.m4a,.ogg,.flac,.aac,audio/*" style="display:none;" />
        </div>

        <div id="localAudioWrap" class="hidden" style="margin-bottom:12px;">
          <div class="row" style="justify-content:space-between; margin-bottom:6px;">
            <label style="margin:0;">原音频试听与起止区间截取</label>
            <button id="btnPlaySelection" class="btn btn-ghost" type="button" onclick="togglePlaySelection()">试听选中区间</button>
          </div>
          <audio id="localAudioPlayer" controls style="margin-bottom:10px;"></audio>

          <div id="dualRangeWrap" class="dual-range-box hidden">
            <div class="dual-range-head">
              <span>起始：<strong id="rangeStartLabel" class="mono">0.0s</strong></span>
              <span id="rangeDurLabel" class="badge online">已选 0.0s</span>
              <span>结束：<strong id="rangeEndLabel" class="mono">0.0s</strong></span>
            </div>
            <div class="dual-range">
              <div class="dual-track"></div>
              <div id="dualRangeFill" class="dual-fill" style="left:0%; width:100%;"></div>
              <input id="rangeStart" type="range" min="0" max="20" step="0.1" value="0" />
              <input id="rangeEnd" type="range" min="0" max="20" step="0.1" value="20" />
            </div>
            <div class="hint" style="margin-top:6px;">拖动左右双滑杆精确框选人声片段（也可以在下方手动微调数字）</div>
          </div>
        </div>

        <div class="row">
          <div class="field">
            <label for="upStartSec">起始秒（可选）</label>
            <input id="upStartSec" type="number" step="0.1" min="0" placeholder="如 0" />
          </div>
          <div class="field">
            <label for="upEndSec">结束秒（可选）</label>
            <input id="upEndSec" type="number" step="0.1" min="0" placeholder="如 15" />
          </div>
        </div>

        <div class="row" style="justify-content:space-between; margin-bottom:12px;">
          <label class="chk-row">
            <input id="upRemoveBgm" type="checkbox" checked />
            <span>自动去除背景音 / BGM（UVR5 MDX-Net 提取纯干声）</span>
          </label>
          <button id="refineBtn" class="btn" type="submit">① 炼制纯干声并识别台词</button>
        </div>
        <div id="upMsg" class="msg"></div>
      </form>

      <!-- 第二步：纯干声试听确认 → 填信息并入库 -->
      <div id="refinePreviewBox" class="step-panel step-ready hidden">
        <div class="step-header">
          <span>第二步：试听纯干声并确认参考台词后入库</span>
          <span id="refineMetaBadge" class="badge online">纯干声已就绪</span>
        </div>
        <div style="margin-bottom:12px;">
          <label style="display:block; margin-bottom:6px;">炼制后的纯干声音频（确认干净无背景音后再上传）</label>
          <audio id="refinedAudioPlayer" controls></audio>
        </div>
        <form id="commitVoiceForm">
          <div class="field">
            <label for="upTranscript">识别出的参考台词（可直接修改纠错）</label>
            <textarea id="upTranscript" required placeholder="请确认或修改纯干声对应的准确台词"></textarea>
          </div>
          <div class="row">
            <div class="field">
              <label for="upVoiceId">音色 ID（英文字母/数字/_/-）</label>
              <input id="upVoiceId" type="text" placeholder="例如 my_char_01" required pattern="[A-Za-z0-9_-]{1,48}" />
            </div>
            <div class="field">
              <label for="upDisplayName">中文展示名（可选）</label>
              <input id="upDisplayName" type="text" placeholder="例如 温柔女声" />
            </div>
            <div class="field">
              <label for="upTarget">保存目标</label>
              <select id="upTarget">
                <option value="public_direct">直接发布到「公共声音库」（免审核，全员立即可用）</option>
                <option value="private">保存到「我的私有声音库」（仅自己可见）</option>
              </select>
            </div>
          </div>
          <div class="row" style="gap:10px;">
            <button id="commitBtn" class="btn" type="submit">② 确认无误，上传入库</button>
            <button class="btn btn-ghost" type="button" onclick="resetRefineStep()">重新调区间 / 重炼</button>
          </div>
          <div id="commitMsg" class="msg"></div>
        </form>
      </div>
    </div>

    <div id="ttsPreviewCard" class="card hidden">
      <div class="card-title">
        <span>Colab 在线实时合成试听</span>
        <span class="hint">可直接选音色点「立即合成试听」，或点下方卡片「在线试听」</span>
      </div>
      <div class="grid2" style="margin-bottom:8px;">
        <div class="field" style="margin-bottom:0;">
          <label>选择试听音色</label>
          <select id="ttsPreviewVoice"></select>
        </div>
        <div class="field" style="margin-bottom:0;">
          <label>语速</label>
          <select id="ttsPreviewSpeed">
            <option value="0.85">0.85x（偏慢）</option>
            <option value="1.0" selected>1.0x（标准）</option>
            <option value="1.1">1.1x（稍快）</option>
            <option value="1.2">1.2x（较快）</option>
          </select>
        </div>
      </div>
      <div class="row" style="gap:8px; align-items:stretch; margin-bottom:8px;">
        <input id="ttsSampleText" type="text" style="flex:1; min-width:200px;" value="你好，这是使用当前音色实时合成的试听效果。" placeholder="输入要实时合成试听的台词（最多 200 字）" />
        <button id="ttsPreviewBtn" class="btn" type="button" onclick="runSelectedTtsPreview()">立即合成试听</button>
      </div>
      <div id="ttsPreviewMsg" class="msg"></div>
      <div id="ttsPlayerWrap" class="hidden" style="margin-top:8px;">
        <div id="ttsPlayerLabel" class="hint" style="margin-bottom:4px;"></div>
        <audio id="ttsPlayer" controls></audio>
      </div>
    </div>

    <div class="card">
      <div class="card-title">
        <span id="privateVoicesTitle">我的私有声音库</span>
        <span id="privateVoicesCount" class="hint"></span>
      </div>
      <div id="privateVoiceList"></div>
    </div>

    <div class="card">
      <div class="card-title">
        <span>公共声音库（全员可用）</span>
        <div class="row" style="gap:8px;">
          <input id="pubSearch" type="text" placeholder="搜索音色名或 ID..." style="width:180px; padding:6px 10px; font-size:12px;" oninput="renderPublicVoices()" />
          <span id="publicVoicesCount" class="hint"></span>
        </div>
      </div>
      <div id="publicVoiceList"></div>
    </div>
  </section>

  <!-- TAB 3: 管理员专属 - 公共库投稿审核 -->
  <section id="panel-pending" class="hidden">
    <div class="card">
      <div class="card-title">
        <span>待审核公共库投稿</span>
        <span class="hint">批准后自动并入 drama3_fast 公共库并在 Colab 热重载生效</span>
      </div>
      <div id="pendingVoiceList"></div>
    </div>
  </section>

  <!-- TAB 4: 管理员专属 - 用户管理 -->
  <section id="panel-users" class="hidden">
    <div class="card">
      <div class="card-title">
        <span>给朋友开通新账号（仅管理员可操作）</span>
        <span class="hint">新账号登录本站后只能看到个人页，无法进入管理页</span>
      </div>
      <form id="createUserForm">
        <div class="row">
          <div class="field">
            <label for="cuUsername">用户名（2~32位英文/数字）</label>
            <input id="cuUsername" type="text" placeholder="例如 friend01" required pattern="[A-Za-z0-9_.-]{2,32}" />
          </div>
          <div class="field">
            <label for="cuPassword">初始密码（至少6位）</label>
            <input id="cuPassword" type="text" placeholder="设置登录密码" required minlength="6" />
          </div>
          <div class="field">
            <label for="cuDisplay">昵称备注</label>
            <input id="cuDisplay" type="text" placeholder="例如 小王" />
          </div>
          <div class="field" style="max-width:120px;">
            <label for="cuMaxKeys">Key 上限</label>
            <input id="cuMaxKeys" type="number" min="1" max="50" value="5" />
          </div>
        </div>
        <div class="row" style="justify-content:space-between;">
          <label style="display:flex; align-items:center; gap:6px; cursor:pointer;">
            <input id="cuCanUpload" type="checkbox" checked /> 允许该用户上传私有音色 & 投稿公共库
          </label>
          <button class="btn" type="submit">创建用户账号</button>
        </div>
        <div id="userMsg" class="msg"></div>
      </form>
    </div>

    <div class="card">
      <div class="card-title">
        <span>已开通账号列表</span>
        <span id="usersCountHint" class="hint"></span>
      </div>
      <div class="table-wrap">
        <table>
          <thead>
            <tr>
              <th>用户名</th>
              <th>昵称</th>
              <th>角色</th>
              <th>上传音色</th>
              <th>Key 数 / 上限</th>
              <th>状态</th>
              <th>操作</th>
            </tr>
          </thead>
          <tbody id="usersTbody"></tbody>
        </table>
      </div>
    </div>
  </section>
</div>

<!-- 修改密码弹窗 -->
<div id="pwdModal" class="modal-mask hidden">
  <div class="card modal-card">
    <div class="card-title">
      <span>修改登录密码</span>
      <button class="btn btn-ghost" type="button" onclick="closePwdModal()">关闭</button>
    </div>
    <form id="pwdForm">
      <div class="field">
        <label for="oldPwd">原密码</label>
        <input id="oldPwd" type="password" required />
      </div>
      <div class="field">
        <label for="newPwd">新密码（至少 6 位）</label>
        <input id="newPwd" type="password" minlength="6" required />
      </div>
      <button class="btn" type="submit" style="width:100%;">确认修改</button>
      <div id="pwdMsg" class="msg"></div>
    </form>
  </div>
</div>

<!-- 修改音色 ID 与显示名弹窗 -->
<div id="renameVoiceModal" class="modal-mask hidden">
  <div class="card modal-card">
    <div class="card-title">
      <span>修改音色 ID 与显示名</span>
      <button class="btn btn-ghost" type="button" onclick="closeRenameModal()">关闭</button>
    </div>
    <form id="renameVoiceForm">
      <input id="rnTier" type="hidden" />
      <input id="rnOldId" type="hidden" />
      <div class="field">
        <label for="rnNewId">音色 ID（英文字母/数字/_/-）</label>
        <input id="rnNewId" type="text" required pattern="[A-Za-z0-9_-]{1,48}" />
      </div>
      <div class="field">
        <label for="rnDisplayName">中文显示名</label>
        <input id="rnDisplayName" type="text" maxlength="40" placeholder="例如 温柔女声" />
      </div>
      <button id="rnBtn" class="btn" type="submit" style="width:100%;">保存修改并热更新</button>
      <div id="rnMsg" class="msg"></div>
    </form>
  </div>
</div>

<script>
const TOKEN_KEY = "drama3_portal_session_v2";
const APP_BASE = location.pathname.replace(/\\/+$/, "");
let TTS_ORIGIN = "__TTS_PUBLIC_ORIGIN__";
if (!TTS_ORIGIN || TTS_ORIGIN.startsWith("__")) TTS_ORIGIN = location.origin;
let sessionToken = localStorage.getItem(TOKEN_KEY) || "";
let currentUser = null;
let isColabOnline = false;
let offlineStreak = 0;
let cachedVoices = { public: [], private: [], pending: [] };
let localBlobUrl = null;
let selectedVoiceFile = null;
let audioTotalDuration = 0;
let currentRefineId = "";
let selectionPlayActive = false;
let ttsBlobUrl = null;
let statusTimer = null;

function esc(s) {
  return String(s ?? "").replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}
function showMsg(id, txt, isErr) {
  const el = document.getElementById(id);
  el.textContent = txt;
  el.className = "msg " + (isErr ? "err" : "ok");
}
function clearMsg(id) {
  const el = document.getElementById(id);
  el.className = "msg"; el.textContent = "";
}
function copyText(txt) {
  if (navigator.clipboard) {
    navigator.clipboard.writeText(txt).then(() => alert("已复制：" + txt)).catch(() => prompt("请手动复制：", txt));
  } else {
    prompt("请手动复制：", txt);
  }
}

async function apiFetch(path, opts = {}) {
  const fullPath = path.startsWith("/") ? (APP_BASE + path) : path;
  const headers = Object.assign({}, opts.headers || {}, { "Authorization": "Bearer " + sessionToken });
  const r = await fetch(fullPath, Object.assign({}, opts, { headers }));
  if (r.status === 401) {
    logout("登录状态已过期，请重新登录");
    throw new Error("未登录");
  }
  return r;
}

function switchTab(name) {
  for (const b of document.querySelectorAll("#navTabs .tab")) {
    b.classList.toggle("active", b.dataset.tab === name);
  }
  for (const id of ["overview", "voices", "pending", "users"]) {
    const sec = document.getElementById("panel-" + id);
    if (sec) sec.classList.toggle("hidden", id !== name);
  }
}

function applyRoleUI(user) {
  const isAdmin = user.role === "admin";
  document.getElementById("headerTitle").textContent = isAdmin ? "Drama 3 TTS 管理后台" : "Drama 3 TTS 用户中心";
  document.getElementById("headerSub").textContent = `当前账号：${user.display_name} (@${user.username})`;
  const rb = document.getElementById("roleBadge");
  rb.className = "badge " + (isAdmin ? "admin" : "user");
  rb.textContent = isAdmin ? "管理员" : "普通用户";

  document.getElementById("tabBtnPending").classList.toggle("hidden", !isAdmin);
  document.getElementById("tabBtnUsers").classList.toggle("hidden", !isAdmin);
  document.getElementById("adminKeyRoleWrap").classList.toggle("hidden", !isAdmin);
  document.getElementById("thKeyOwner").classList.toggle("hidden", !isAdmin);
  document.getElementById("keysCardTitle").textContent = isAdmin ? "全站 API Key 管理" : "我的专属 API Key（自助创建与管理）";
  document.getElementById("privateVoicesTitle").textContent = isAdmin ? "全站私有声音库" : "我的私有声音库（仅自己可见）";
  document.getElementById("uploadVoiceCard").classList.toggle("hidden", !isAdmin && !user.can_upload_voice);

  document.getElementById("epFishBase").textContent = "Base URL: " + TTS_ORIGIN;
  document.getElementById("epFishTts").textContent = "POST " + TTS_ORIGIN + "/v1/tts";
  document.getElementById("epOpenaiBase").textContent = "Base URL: " + TTS_ORIGIN + "/v1";
  document.getElementById("epOpenaiSpeech").textContent = "POST " + TTS_ORIGIN + "/v1/audio/speech";
}

async function initSession() {
  if (!sessionToken) return;
  try {
    const r = await fetch(APP_BASE + "/portal-api/me", { headers: { "Authorization": "Bearer " + sessionToken } });
    if (!r.ok) { logout(); return; }
    const data = await r.json();
    currentUser = data.user;
    document.getElementById("loginView").classList.add("hidden");
    document.getElementById("appView").classList.remove("hidden");
    applyRoleUI(currentUser);
    switchTab("overview");
    await refreshAll();
    if (statusTimer) clearInterval(statusTimer);
    statusTimer = setInterval(loadStatus, 12000);
  } catch (_) {}
}

function logout(tip) {
  if (statusTimer) { clearInterval(statusTimer); statusTimer = null; }
  localStorage.removeItem(TOKEN_KEY);
  sessionToken = "";
  currentUser = null;
  document.getElementById("appView").classList.add("hidden");
  document.getElementById("loginView").classList.remove("hidden");
  document.getElementById("loginPass").value = "";
  if (tip) showMsg("loginMsg", tip, true);
}

async function loadStatus() {
  if (!sessionToken) return;
  try {
    const r = await apiFetch("/portal-api/status");
    if (!r.ok) return;
    const st = await r.json();
    const prevOnline = isColabOnline;
    if (st.online) {
      offlineStreak = 0;
      isColabOnline = true;
    } else if (isColabOnline) {
      // 前端二级防抖：若之前处于在线态，需连续 2 次确认离线才隐藏试听卡片，彻底杜绝闪烁消失
      offlineStreak += 1;
      if (offlineStreak >= 2 || st.power_state === "stopping") {
        isColabOnline = false;
      }
    } else {
      isColabOnline = false;
    }
    const badge = document.getElementById("statusBadge");
    if (isColabOnline) {
      badge.className = "badge online";
      badge.innerHTML = '<span class="dot"></span>Colab 在线';
    } else if (st.power_state === "starting") {
      badge.className = "badge starting";
      badge.innerHTML = '<span class="dot"></span>开机中...';
    } else {
      badge.className = "badge offline";
      badge.innerHTML = '<span class="dot"></span>Colab 未开机';
    }
    document.getElementById("statOnline").textContent = isColabOnline ? "在线可用" : (st.power_state === "starting" ? "启动中" : "已关机");
    if (st.online) {
      document.getElementById("statGpu").textContent = st.gpu_name || "NVIDIA GPU";
      document.getElementById("statVram").textContent = st.vram_total_mb ? `${st.vram_used_mb} / ${st.vram_total_mb} MB` : "-";
    } else if (!isColabOnline) {
      document.getElementById("statGpu").textContent = "-";
      document.getElementById("statVram").textContent = "-";
    }
    document.getElementById("statVoiceCount").textContent = `${isColabOnline ? (st.online_voices_count || st.public_voices_count || 0) : (st.public_voices_count || 0)} 个`;
    document.getElementById("colabMetaHint").textContent = isColabOnline ? "当前推理在线，可直接调用或试听" : "当前推理未开机，仍可管理 Key 与上传音色";
    document.getElementById("ttsPreviewCard").classList.toggle("hidden", !isColabOnline);
    if (prevOnline !== isColabOnline && ((cachedVoices.public || []).length || (cachedVoices.private || []).length)) {
      renderVoiceLists();
    }
  } catch (_) {}
}

async function loadKeys() {
  const r = await apiFetch("/portal-api/keys");
  const data = await r.json();
  const keys = data.keys || [];
  const isAdmin = currentUser.role === "admin";
  document.getElementById("keysLimitHint").textContent = isAdmin
    ? `全站共 ${keys.length} 个 API Key`
    : `已创建 ${keys.length} / ${currentUser.max_keys} 个（仅你本人可见）`;

  const tbody = document.getElementById("keysTbody");
  if (!keys.length) {
    tbody.innerHTML = `<tr><td colspan="7" class="hint" style="text-align:center; padding:18px;">暂无 API Key，请在上方点击「生成新 Key」创建一个用于手机或酒馆。</td></tr>`;
    return;
  }
  tbody.innerHTML = keys.map(k => {
    const kid = esc(k.id);
    const enabled = k.enabled !== false;
    const reqCnt = Number(k.request_count || 0);
    return `<tr>
      <td>${esc(k.name)}</td>
      <td class="mono">${esc(k.key_preview || k.masked_key || k.id)}</td>
      <td><span class="badge">${esc(k.role || "tts_only")}</span></td>
      ${isAdmin ? `<td class="mono">${esc(k.owner_username || "-")}</td>` : ""}
      <td class="mono">${reqCnt}</td>
      <td><span class="badge ${enabled ? 'online' : 'offline'}">${enabled ? '启用' : '停用'}</span></td>
      <td class="row" style="gap:6px;">
        <button class="btn btn-ghost" type="button" onclick="toggleKey('${kid}', ${!enabled})">${enabled ? '停用' : '启用'}</button>
        <button class="btn btn-danger" type="button" onclick="deleteKey('${kid}')">删除</button>
      </td>
    </tr>`;
  }).join("");
}

async function toggleKey(kid, nextEnabled) {
  clearMsg("keyMsg");
  const r = await apiFetch(`/portal-api/keys/${encodeURIComponent(kid)}`, {
    method: "PATCH",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ enabled: nextEnabled }),
  });
  if (!r.ok) return showMsg("keyMsg", "操作失败：" + (await r.text()).slice(0, 150), true);
  await loadKeys();
}

async function deleteKey(kid) {
  if (!confirm("确定永久删除并吊销该 API Key 吗？")) return;
  clearMsg("keyMsg");
  const r = await apiFetch(`/portal-api/keys/${encodeURIComponent(kid)}`, { method: "DELETE" });
  if (!r.ok) return showMsg("keyMsg", "删除失败：" + (await r.text()).slice(0, 150), true);
  await loadKeys();
}

function voiceCardHtml(v, tier) {
  const vid = esc(v.voice_id);
  const dnameRaw = v.display_name || v.voice_id;
  const title = v.display_name && v.display_name !== v.voice_id ? `${esc(v.display_name)} <span class="mono hint">(${vid})</span>` : `<span class="mono">${vid}</span>`;
  const ownerTag = v.owner_username ? `<span class="badge" style="margin-left:6px;">@${esc(v.owner_username)}</span>` : "";
  const audioSrc = `${APP_BASE}/portal-api/voices/audio/${tier}/${encodeURIComponent(v.voice_id)}?st=${encodeURIComponent(sessionToken)}&t=${Math.floor(v.updated_at || 0)}`;
  const isAdmin = currentUser && currentUser.role === "admin";
  const isMine = currentUser && v.owner_username && v.owner_username === currentUser.username;
  const canEdit = tier === "private" || (tier === "public" && (isAdmin || isMine));
  let actions = `<button class="btn btn-ghost" type="button" onclick="copyText('${vid}')">复制 ID</button>`;
  if (isColabOnline && tier !== "pending") {
    actions += `<button class="btn btn-ghost" type="button" onclick="runTtsPreview('${vid}', this)">在线试听</button>`;
  }
  if (canEdit && tier !== "pending") {
    actions += `<button class="btn btn-ghost" type="button" data-tier="${tier}" data-vid="${vid}" data-dname="${esc(dnameRaw)}" onclick="openRenameModal(this)">改名/改ID</button>`;
  }
  if (tier === "private") {
    actions += `<button class="btn btn-ok" type="button" onclick="submitPrivateToPublic('${vid}')">发布到公共库</button>`;
    actions += `<button class="btn btn-danger" type="button" onclick="deletePrivateVoice('${vid}')">删除</button>`;
  } else if (tier === "pending" && isAdmin) {
    actions += `<button class="btn btn-ok" type="button" onclick="approvePending('${vid}')">批准入公共库</button>`;
    actions += `<button class="btn btn-danger" type="button" onclick="rejectPending('${vid}')">驳回</button>`;
  } else if (tier === "public" && isAdmin) {
    actions += `<button class="btn btn-danger" type="button" onclick="deletePublicVoice('${vid}')">删除</button>`;
  }
  return `<div class="item-box">
    <div class="item-head">
      <div><strong>${title}</strong>${ownerTag} <span class="hint" style="margin-left:6px;">${Number(v.duration_sec || 0).toFixed(1)}s</span></div>
      <div class="row" style="gap:6px;">${actions}</div>
    </div>
    <div class="transcript">${esc(v.transcript || "（无转写台词）")}</div>
    <audio controls preload="none" src="${audioSrc}"></audio>
  </div>`;
}

function renderPublicVoices() {
  const q = (document.getElementById("pubSearch").value || "").trim().toLowerCase();
  const list = (cachedVoices.public || []).filter(v => !q || v.voice_id.toLowerCase().includes(q) || (v.display_name || "").toLowerCase().includes(q));
  document.getElementById("publicVoicesCount").textContent = `${list.length} / ${(cachedVoices.public || []).length} 个`;
  const box = document.getElementById("publicVoiceList");
  box.innerHTML = list.length ? list.map(v => voiceCardHtml(v, "public")).join("") : '<div class="hint">没有匹配的公共音色</div>';
}

function populatePreviewVoiceSelect() {
  const sel = document.getElementById("ttsPreviewVoice");
  if (!sel) return;
  const prev = sel.value;
  const priv = cachedVoices.private || [];
  const pub = cachedVoices.public || [];
  let html = "";
  const fmt = (v) => {
    const id = esc(v.voice_id);
    const dn = v.display_name && v.display_name !== v.voice_id ? `${esc(v.display_name)} (${id})` : id;
    return `<option value="${id}">${dn}</option>`;
  };
  if (priv.length) {
    html += `<optgroup label="私有声音库 (${priv.length})">${priv.map(fmt).join("")}</optgroup>`;
  }
  if (pub.length) {
    html += `<optgroup label="公共声音库 (${pub.length})">${pub.map(fmt).join("")}</optgroup>`;
  }
  sel.innerHTML = html || '<option value="">暂无可用音色</option>';
  if (prev && Array.from(sel.options).some(o => o.value === prev)) {
    sel.value = prev;
  }
}

function renderVoiceLists() {
  const priv = cachedVoices.private || [];
  document.getElementById("privateVoicesCount").textContent = `共 ${priv.length} 个`;
  document.getElementById("privateVoiceList").innerHTML = priv.length
    ? priv.map(v => voiceCardHtml(v, "private")).join("")
    : '<div class="hint">暂无私有音色，你可以在上方上传 MP3 炼制专属音色。</div>';
  renderPublicVoices();
  populatePreviewVoiceSelect();

  if (currentUser && currentUser.role === "admin") {
    const pend = cachedVoices.pending || [];
    document.getElementById("pendingCountTag").textContent = pend.length ? `(${pend.length})` : "";
    document.getElementById("pendingVoiceList").innerHTML = pend.length
      ? pend.map(v => voiceCardHtml(v, "pending")).join("")
      : '<div class="hint">当前没有待审核的公共库投稿。</div>';
  }
}

async function loadVoices() {
  const r = await apiFetch("/portal-api/voices");
  cachedVoices = await r.json();
  renderVoiceLists();
}

async function runSelectedTtsPreview() {
  const sel = document.getElementById("ttsPreviewVoice");
  const vid = sel ? sel.value : "";
  if (!vid) return showMsg("ttsPreviewMsg", "请先选择一个音色", true);
  await runTtsPreview(vid, document.getElementById("ttsPreviewBtn"));
}

async function runTtsPreview(vid, btn) {
  clearMsg("ttsPreviewMsg");
  const text = (document.getElementById("ttsSampleText").value || "").trim();
  if (!text) return showMsg("ttsPreviewMsg", "请输入试听文本", true);
  const sel = document.getElementById("ttsPreviewVoice");
  if (sel && Array.from(sel.options).some(o => o.value === vid)) {
    sel.value = vid;
  }
  const speedEl = document.getElementById("ttsPreviewSpeed");
  const speed = speedEl ? parseFloat(speedEl.value || "1.0") : 1.0;
  const card = document.getElementById("ttsPreviewCard");
  if (card && !card.classList.contains("hidden")) {
    card.scrollIntoView({ behavior: "smooth", block: "nearest" });
  }
  const synthBtn = document.getElementById("ttsPreviewBtn");
  const targets = [btn, synthBtn].filter((el, i, arr) => el && arr.indexOf(el) === i);
  const savedLabels = targets.map(el => el.textContent);
  targets.forEach(el => { el.disabled = true; el.textContent = "合成中..."; });
  showMsg("ttsPreviewMsg", `正在使用「${vid}」实时合成，请稍候...`);
  try {
    const t0 = performance.now();
    const r = await apiFetch("/portal-api/tts-preview", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ voice_id: vid, text, speed }),
    });
    if (!r.ok) throw new Error((await r.text()).slice(0, 200));
    const blob = await r.blob();
    const sec = ((performance.now() - t0) / 1000).toFixed(1);
    if (ttsBlobUrl) URL.revokeObjectURL(ttsBlobUrl);
    ttsBlobUrl = URL.createObjectURL(blob);
    document.getElementById("ttsPlayerLabel").textContent = `当前实时合成音色：${vid}（语速 ${speed}x，耗时 ${sec}s）`;
    document.getElementById("ttsPlayerWrap").classList.remove("hidden");
    const p = document.getElementById("ttsPlayer");
    p.src = ttsBlobUrl;
    p.play().catch(() => {});
    showMsg("ttsPreviewMsg", `合成完成（${sec}s），已开始播放`);
  } catch (e) {
    showMsg("ttsPreviewMsg", "在线试听失败：" + e.message, true);
  } finally {
    targets.forEach((el, i) => { el.disabled = false; el.textContent = savedLabels[i]; });
  }
}

async function submitPrivateToPublic(vid) {
  const dn = prompt(`将私有音色「${vid}」直接发布到公共库（免审核，全员立即可用），可填写中文展示名（留空沿用原名）：`, "") ?? null;
  if (dn === null) return;
  const r = await apiFetch(`/portal-api/voices/private/${encodeURIComponent(vid)}/submit-public`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ display_name: dn.trim() }),
  });
  const txt = await r.text();
  if (!r.ok) return alert("发布失败：" + txt.slice(0, 180));
  alert("已直接发布到公共声音库并热更新生效，全员立即可用！");
  await loadVoices();
}

function openRenameModal(btn) {
  clearMsg("rnMsg");
  document.getElementById("rnTier").value = btn.dataset.tier || "public";
  document.getElementById("rnOldId").value = btn.dataset.vid || "";
  document.getElementById("rnNewId").value = btn.dataset.vid || "";
  document.getElementById("rnDisplayName").value = btn.dataset.dname || "";
  document.getElementById("renameVoiceModal").classList.remove("hidden");
}
function closeRenameModal() { document.getElementById("renameVoiceModal").classList.add("hidden"); }

async function deletePrivateVoice(vid) {
  if (!confirm(`确定删除私有音色「${vid}」吗？`)) return;
  const r = await apiFetch(`/portal-api/voices/private/${encodeURIComponent(vid)}`, { method: "DELETE" });
  if (!r.ok) return alert("删除失败：" + (await r.text()).slice(0, 180));
  await loadVoices();
}

async function approvePending(vid) {
  const r = await apiFetch(`/portal-api/admin/pending/${encodeURIComponent(vid)}/approve`, { method: "POST" });
  if (!r.ok) return alert("审核批准失败：" + (await r.text()).slice(0, 180));
  await refreshAll();
}

async function rejectPending(vid) {
  if (!confirm(`确定驳回并删除投稿「${vid}」吗？`)) return;
  const r = await apiFetch(`/portal-api/admin/pending/${encodeURIComponent(vid)}`, { method: "DELETE" });
  if (!r.ok) return alert("驳回失败：" + (await r.text()).slice(0, 180));
  await loadVoices();
}

async function deletePublicVoice(vid) {
  if (!confirm(`确定从公共库删除音色「${vid}」吗？`)) return;
  const r = await apiFetch(`/portal-api/admin/public/${encodeURIComponent(vid)}`, { method: "DELETE" });
  if (!r.ok) return alert("删除失败：" + (await r.text()).slice(0, 180));
  await loadVoices();
}

async function loadUsers() {
  if (!currentUser || currentUser.role !== "admin") return;
  const r = await apiFetch("/portal-api/admin/users");
  const data = await r.json();
  const users = data.users || [];
  document.getElementById("usersCountHint").textContent = `共 ${users.length} 个账号`;
  document.getElementById("usersTbody").innerHTML = users.map(u => {
    const un = esc(u.username);
    const isAdm = u.role === "admin";
    return `<tr>
      <td class="mono">${un}</td>
      <td>${esc(u.display_name)}</td>
      <td><span class="badge ${isAdm ? 'admin' : 'user'}">${isAdm ? '管理员' : '普通用户'}</span></td>
      <td>${u.can_upload_voice ? '允许' : '禁止'}</td>
      <td>${(u.key_ids || []).length} / ${u.max_keys}</td>
      <td><span class="badge ${u.enabled ? 'online' : 'offline'}">${u.enabled ? '正常' : '已禁用'}</span></td>
      <td class="row" style="gap:6px;">
        <button class="btn btn-ghost" type="button" onclick="resetUserPwd('${un}')">重置密码</button>
        ${isAdm ? '' : `
          <button class="btn btn-ghost" type="button" onclick="toggleUserEnabled('${un}', ${!u.enabled})">${u.enabled ? '禁用' : '启用'}</button>
          <button class="btn btn-danger" type="button" onclick="deleteUser('${un}')">删除</button>
        `}
      </td>
    </tr>`;
  }).join("");
}

async function resetUserPwd(un) {
  const np = prompt(`为用户「${un}」输入新密码（至少 6 位）：`);
  if (!np) return;
  const r = await apiFetch(`/portal-api/admin/users/${encodeURIComponent(un)}`, {
    method: "PATCH",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ new_password: np }),
  });
  if (!r.ok) return alert("重置失败：" + (await r.text()).slice(0, 180));
  alert(`用户「${un}」密码已更新，旧登录会话已自动失效。`);
}

async function toggleUserEnabled(un, nextVal) {
  const r = await apiFetch(`/portal-api/admin/users/${encodeURIComponent(un)}`, {
    method: "PATCH",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ enabled: nextVal }),
  });
  if (!r.ok) return alert("操作失败：" + (await r.text()).slice(0, 180));
  await loadUsers();
}

async function deleteUser(un) {
  if (!confirm(`确定删除用户「${un}」并连带吊销其名下全部 API Key 吗？`)) return;
  const r = await apiFetch(`/portal-api/admin/users/${encodeURIComponent(un)}`, { method: "DELETE" });
  if (!r.ok) return alert("删除失败：" + (await r.text()).slice(0, 180));
  await refreshAll();
}

async function refreshAll() {
  await Promise.all([loadStatus(), loadKeys(), loadVoices(), loadUsers()]);
}

function openPwdModal() { clearMsg("pwdMsg"); document.getElementById("oldPwd").value = ""; document.getElementById("newPwd").value = ""; document.getElementById("pwdModal").classList.remove("hidden"); }
function closePwdModal() { document.getElementById("pwdModal").classList.add("hidden"); }

document.getElementById("loginForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  clearMsg("loginMsg");
  const btn = document.getElementById("loginBtn");
  btn.disabled = true;
  try {
    const r = await fetch(APP_BASE + "/portal-api/login", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        username: document.getElementById("loginUser").value.trim(),
        password: document.getElementById("loginPass").value,
      }),
    });
    const txt = await r.text();
    let d = {}; try { d = JSON.parse(txt); } catch (_) {}
    if (!r.ok) return showMsg("loginMsg", d.detail || "账号或密码错误", true);
    sessionToken = d.token;
    localStorage.setItem(TOKEN_KEY, sessionToken);
    await document.getElementById("renameVoiceForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  clearMsg("rnMsg");
  const tier = document.getElementById("rnTier").value;
  const oldId = document.getElementById("rnOldId").value;
  const newId = document.getElementById("rnNewId").value.trim();
  const dname = document.getElementById("rnDisplayName").value.trim();
  const btn = document.getElementById("rnBtn");
  btn.disabled = true; btn.textContent = "保存并热更新中...";
  try {
    const r = await apiFetch(`/portal-api/voices/${encodeURIComponent(tier)}/${encodeURIComponent(oldId)}`, {
      method: "PATCH",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ new_voice_id: newId, display_name: dname }),
    });
    const txt = await r.text();
    let d = {}; try { d = JSON.parse(txt); } catch (_) {}
    if (!r.ok) return showMsg("rnMsg", d.detail || txt.slice(0, 180), true);
    showMsg("rnMsg", d.message || "修改成功！", false);
    await loadVoices();
    setTimeout(closeRenameModal, 700);
  } catch (err) {
    showMsg("rnMsg", "修改失败：" + err.message, true);
  } finally {
    btn.disabled = false; btn.textContent = "保存修改并热更新";
  }
});

initSession();
  } catch (err) {
    showMsg("loginMsg", "网络异常：" + err.message, true);
  } finally {
    btn.disabled = false;
  }
});

document.getElementById("createKeyForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  clearMsg("keyMsg");
  document.getElementById("newKeyReveal").classList.add("hidden");
  const btn = document.getElementById("createKeyBtn");
  btn.disabled = true;
  try {
    const body = { name: document.getElementById("newKeyName").value.trim() };
    if (currentUser.role === "admin") body.role = document.getElementById("newKeyRole").value;
    const r = await apiFetch("/portal-api/keys", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    });
    const txt = await r.text();
    let d = {}; try { d = JSON.parse(txt); } catch (_) {}
    if (!r.ok) return showMsg("keyMsg", d.detail || txt.slice(0, 180), true);
    document.getElementById("newKeyPlain").textContent = d.key.key;
    document.getElementById("newKeyReveal").classList.remove("hidden");
    document.getElementById("newKeyName").value = "";
    await loadKeys();
  } finally {
    btn.disabled = false;
  }
});

function updateDualRangeVisuals(source) {
  const rs = document.getElementById("rangeStart");
  const re = document.getElementById("rangeEnd");
  const inpS = document.getElementById("upStartSec");
  const inpE = document.getElementById("upEndSec");
  const maxDur = Math.max(2.0, audioTotalDuration || 20.0);
  const minGap = Math.min(1.5, maxDur * 0.5);

  let s = source === "num" ? parseFloat(inpS.value) : parseFloat(rs.value);
  let e = source === "num" ? parseFloat(inpE.value) : parseFloat(re.value);
  if (!Number.isFinite(s)) s = 0;
  if (!Number.isFinite(e)) e = Math.min(maxDur, 18.0);
  s = Math.max(0, Math.min(maxDur, s));
  e = Math.max(0, Math.min(maxDur, e));

  if (source === "start" && s > e - minGap) {
    s = Math.max(0, e - minGap);
  } else if (source === "end" && e < s + minGap) {
    e = Math.min(maxDur, s + minGap);
  } else if (e < s + minGap) {
    e = Math.min(maxDur, s + minGap);
  }

  s = Math.round(s * 10) / 10;
  e = Math.round(e * 10) / 10;
  rs.value = s.toFixed(1);
  re.value = e.toFixed(1);
  if (source !== "num" || inpS.value !== "") inpS.value = s.toFixed(1);
  if (source !== "num" || inpE.value !== "") inpE.value = e.toFixed(1);

  const pStart = (s / maxDur) * 100;
  const pEnd = (e / maxDur) * 100;
  const fill = document.getElementById("dualRangeFill");
  fill.style.left = pStart.toFixed(2) + "%";
  fill.style.width = Math.max(0, pEnd - pStart).toFixed(2) + "%";
  document.getElementById("rangeStartLabel").textContent = s.toFixed(1) + "s";
  document.getElementById("rangeEndLabel").textContent = e.toFixed(1) + "s";

  const span = Math.max(0, e - s);
  const durBadge = document.getElementById("rangeDurLabel");
  if (span > 22.0) {
    durBadge.className = "badge starting";
    durBadge.textContent = `已选 ${span.toFixed(1)}s（将自动截前 22s · 总长 ${maxDur.toFixed(1)}s）`;
  } else {
    durBadge.className = "badge online";
    durBadge.textContent = `已选 ${span.toFixed(1)}s / 总长 ${maxDur.toFixed(1)}s`;
  }
}

function togglePlaySelection() {
  const player = document.getElementById("localAudioPlayer");
  const btn = document.getElementById("btnPlaySelection");
  if (!player || !player.src) return;
  if (selectionPlayActive && !player.paused) {
    player.pause();
    selectionPlayActive = false;
    btn.textContent = "试听选中区间";
    return;
  }
  const s = parseFloat(document.getElementById("upStartSec").value || "0") || 0;
  player.currentTime = Math.max(0, s);
  selectionPlayActive = true;
  btn.textContent = "停止选区试听";
  player.play().catch(() => {
    selectionPlayActive = false;
    btn.textContent = "试听选中区间";
  });
}

function resetRefineStep() {
  currentRefineId = "";
  document.getElementById("refinePreviewBox").classList.add("hidden");
  clearMsg("commitMsg");
  const rp = document.getElementById("refinedAudioPlayer");
  if (rp) { rp.pause(); rp.removeAttribute("src"); rp.load(); }
}

function handleSelectedVoiceFile(f) {
  if (!f) return;
  selectedVoiceFile = f;
  resetRefineStep();
  clearMsg("upMsg");
  document.getElementById("voiceFileLabel").textContent = `已选择：${f.name} (${(f.size / 1024).toFixed(0)} KB) · 可重新拖拽替换`;
  if (localBlobUrl) URL.revokeObjectURL(localBlobUrl);
  localBlobUrl = URL.createObjectURL(f);
  const player = document.getElementById("localAudioPlayer");
  selectionPlayActive = false;
  document.getElementById("btnPlaySelection").textContent = "试听选中区间";
  player.src = localBlobUrl;
  document.getElementById("localAudioWrap").classList.remove("hidden");

  // 自动根据文件名预填一个合规的音色 ID（若当前未填写）
  const idInput = document.getElementById("upVoiceId");
  if (idInput && !idInput.value.trim()) {
    const stem = (f.name || "").replace(/\\.[^.]+$/, "").replace(/[^A-Za-z0-9_-]+/g, "_").replace(/^_+|_+$/g, "").slice(0, 32);
    if (stem) idInput.value = stem.toLowerCase();
  }
}

document.getElementById("localAudioPlayer").addEventListener("loadedmetadata", (ev) => {
  const dur = Number(ev.target.duration || 0);
  if (!Number.isFinite(dur) || dur <= 0) return;
  audioTotalDuration = Math.round(dur * 10) / 10;
  const rs = document.getElementById("rangeStart");
  const re = document.getElementById("rangeEnd");
  rs.min = "0"; rs.max = audioTotalDuration.toFixed(1); rs.value = "0";
  re.min = "0"; re.max = audioTotalDuration.toFixed(1);
  const initEnd = Math.min(audioTotalDuration, 18.0);
  re.value = initEnd.toFixed(1);
  document.getElementById("upStartSec").value = "0.0";
  document.getElementById("upEndSec").value = initEnd.toFixed(1);
  document.getElementById("dualRangeWrap").classList.remove("hidden");
  updateDualRangeVisuals("init");
});

document.getElementById("localAudioPlayer").addEventListener("timeupdate", (ev) => {
  if (!selectionPlayActive) return;
  const endVal = parseFloat(document.getElementById("upEndSec").value || "");
  if (Number.isFinite(endVal) && ev.target.currentTime >= endVal) {
    ev.target.pause();
    selectionPlayActive = false;
    document.getElementById("btnPlaySelection").textContent = "试听选中区间";
  }
});

document.getElementById("rangeStart").addEventListener("input", () => updateDualRangeVisuals("start"));
document.getElementById("rangeEnd").addEventListener("input", () => updateDualRangeVisuals("end"));
document.getElementById("upStartSec").addEventListener("input", () => updateDualRangeVisuals("num"));
document.getElementById("upEndSec").addEventListener("input", () => updateDualRangeVisuals("num"));

document.getElementById("voiceFile").addEventListener("change", (ev) => {
  const f = ev.target.files && ev.target.files[0];
  handleSelectedVoiceFile(f);
});

(() => {
  const dz = document.getElementById("voiceDropZone");
  if (!dz) return;
  ["dragenter", "dragover"].forEach(evtName => {
    dz.addEventListener(evtName, (e) => {
      e.preventDefault(); e.stopPropagation();
      dz.classList.add("dragover");
    });
  });
  ["dragleave", "drop"].forEach(evtName => {
    dz.addEventListener(evtName, (e) => {
      e.preventDefault(); e.stopPropagation();
      dz.classList.remove("dragover");
    });
  });
  dz.addEventListener("drop", (e) => {
    const f = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0];
    if (f) handleSelectedVoiceFile(f);
  });
})();

document.getElementById("uploadVoiceForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  clearMsg("upMsg");
  clearMsg("commitMsg");
  const f = selectedVoiceFile || (document.getElementById("voiceFile").files && document.getElementById("voiceFile").files[0]);
  if (!f) return showMsg("upMsg", "请先选择或拖拽一个音频文件", true);
  const removeBgm = document.getElementById("upRemoveBgm").checked;
  const btn = document.getElementById("refineBtn");
  btn.disabled = true;
  btn.textContent = removeBgm ? "正在去除背景音并识别台词..." : "正在裁剪提纯并识别台词...";
  try {
    const fd = new FormData();
    fd.append("file", f, f.name);
    const params = new URLSearchParams({
      remove_bgm: removeBgm ? "true" : "false",
    });
    const s = document.getElementById("upStartSec").value.trim();
    const en = document.getElementById("upEndSec").value.trim();
    if (s) params.set("start_sec", s);
    if (en) params.set("end_sec", en);
    const r = await apiFetch("/portal-api/voices/refine?" + params.toString(), { method: "POST", body: fd });
    const txt = await r.text();
    let d = {}; try { d = JSON.parse(txt); } catch (_) {}
    if (!r.ok) return showMsg("upMsg", d.detail || txt.slice(0, 220), true);

    currentRefineId = d.refine_id || "";
    const sepTag = d.vocal_separated ? "UVR5 纯干声（已去背景音）" : "原音提纯（未去背景音）";
    document.getElementById("refineMetaBadge").textContent = `${sepTag} · ${Number(d.duration_sec || 0).toFixed(1)}s`;
    document.getElementById("upTranscript").value = d.transcript || "";
    const audioUrl = `${APP_BASE}/portal-api/voices/refine/${encodeURIComponent(currentRefineId)}/audio?st=${encodeURIComponent(sessionToken)}&t=${Date.now()}`;
    const rp = document.getElementById("refinedAudioPlayer");
    rp.src = audioUrl;
    rp.load();
    const box = document.getElementById("refinePreviewBox");
    box.classList.remove("hidden");
    showMsg("upMsg", `第一步炼制完成（${sepTag}，${Number(d.duration_sec || 0).toFixed(1)}s）！请在下方试听纯干声并核对台词后点击「确认上传入库」。`, false);
    box.scrollIntoView({ behavior: "smooth", block: "nearest" });
  } catch (err) {
    showMsg("upMsg", "炼制失败：" + err.message, true);
  } finally {
    btn.disabled = false; btn.textContent = "① 炼制纯干声并识别台词";
  }
});

document.getElementById("commitVoiceForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  clearMsg("commitMsg");
  if (!currentRefineId) return showMsg("commitMsg", "请先完成第一步「炼制纯干声并识别台词」", true);
  const vid = document.getElementById("upVoiceId").value.trim();
  const dname = document.getElementById("upDisplayName").value.trim();
  const target = document.getElementById("upTarget").value;
  const tr = document.getElementById("upTranscript").value.trim();
  if (!vid) return showMsg("commitMsg", "请填写音色 ID", true);
  if (!tr) return showMsg("commitMsg", "请确认或填写参考台词", true);

  const btn = document.getElementById("commitBtn");
  btn.disabled = true; btn.textContent = "正在入库并热同步到 Colab...";
  try {
    const r = await apiFetch("/portal-api/voices/commit", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        refine_id: currentRefineId,
        voice_id: vid,
        display_name: dname,
        target,
        transcript: tr,
      }),
    });
    const txt = await r.text();
    let d = {}; try { d = JSON.parse(txt); } catch (_) {}
    if (!r.ok) return showMsg("commitMsg", d.detail || txt.slice(0, 220), true);
    showMsg("upMsg", d.message || "上传入库成功！", false);
    resetRefineStep();
    document.getElementById("upVoiceId").value = "";
    document.getElementById("upDisplayName").value = "";
    document.getElementById("upTranscript").value = "";
    await loadVoices();
  } catch (err) {
    showMsg("commitMsg", "入库失败：" + err.message, true);
  } finally {
    btn.disabled = false; btn.textContent = "② 确认无误，上传入库";
  }
});

document.getElementById("createUserForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  clearMsg("userMsg");
  const r = await apiFetch("/portal-api/admin/users", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      username: document.getElementById("cuUsername").value.trim(),
      password: document.getElementById("cuPassword").value,
      display_name: document.getElementById("cuDisplay").value.trim(),
      can_upload_voice: document.getElementById("cuCanUpload").checked,
      max_keys: Number(document.getElementById("cuMaxKeys").value || 5),
    }),
  });
  const txt = await r.text();
  let d = {}; try { d = JSON.parse(txt); } catch (_) {}
  if (!r.ok) return showMsg("userMsg", d.detail || txt.slice(0, 180), true);
  showMsg("userMsg", `已创建用户 @${d.user.username}，可将账号和密码发给对方登录使用。`, false);
  document.getElementById("cuUsername").value = "";
  document.getElementById("cuPassword").value = "";
  document.getElementById("cuDisplay").value = "";
  await loadUsers();
});

document.getElementById("pwdForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  clearMsg("pwdMsg");
  const r = await apiFetch("/portal-api/change-password", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      old_password: document.getElementById("oldPwd").value,
      new_password: document.getElementById("newPwd").value,
    }),
  });
  const txt = await r.text();
  let d = {}; try { d = JSON.parse(txt); } catch (_) {}
  if (!r.ok) return showMsg("pwdMsg", d.detail || txt.slice(0, 180), true);
  if (d.token) {
    sessionToken = d.token;
    localStorage.setItem(TOKEN_KEY, sessionToken);
  }
  showMsg("pwdMsg", "密码修改成功！", false);
  setTimeout(closePwdModal, 900);
});

document.getElementById("renameVoiceForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  clearMsg("rnMsg");
  const tier = document.getElementById("rnTier").value;
  const oldId = document.getElementById("rnOldId").value;
  const newId = document.getElementById("rnNewId").value.trim();
  const dname = document.getElementById("rnDisplayName").value.trim();
  const btn = document.getElementById("rnBtn");
  btn.disabled = true; btn.textContent = "保存并热更新中...";
  try {
    const r = await apiFetch(`/portal-api/voices/${encodeURIComponent(tier)}/${encodeURIComponent(oldId)}`, {
      method: "PATCH",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ new_voice_id: newId, display_name: dname }),
    });
    const txt = await r.text();
    let d = {}; try { d = JSON.parse(txt); } catch (_) {}
    if (!r.ok) return showMsg("rnMsg", d.detail || txt.slice(0, 180), true);
    showMsg("rnMsg", d.message || "修改成功！", false);
    await loadVoices();
    setTimeout(closeRenameModal, 700);
  } catch (err) {
    showMsg("rnMsg", "修改失败：" + err.message, true);
  } finally {
    btn.disabled = false; btn.textContent = "保存修改并热更新";
  }
});

initSession();
</script>
</body>
</html>
"""


def _read_json_dict(path: Path) -> dict[str, Any]:
    if path.is_file():
        try:
            d = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(d, dict):
                return d
        except Exception:
            pass
    return {}


def _write_json_atomic(path: Path, data: Any, mode: int | None = None) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    if mode is not None:
        try:
            os.chmod(tmp, mode)
        except Exception:
            pass
    os.replace(tmp, path)


def _wav_duration(path: Path) -> float:
    try:
        import wave

        with wave.open(str(path), "rb") as wf:
            fr = wf.getframerate() or 1
            return round(wf.getnframes() / float(fr), 2)
    except Exception:
        return 0.0


def _mask_key(raw: str) -> str:
    s = str(raw or "")
    if len(s) <= 12:
        return s[:4] + "***"
    return s[:10] + "***" + s[-4:]


def create_tts_studio_app(colab_ctrl: ColabController, user_store: StudioUserStore | None = None) -> FastAPI:
    """构建专用于 tts.nailong.win 的独立账号分权门户 + Drama 3 安全反代应用。"""
    studio = FastAPI(title="Drama 3 TTS Portal", docs_url=None, redoc_url=None, openapi_url=None)
    store = user_store or StudioUserStore(colab_ctrl.config_path.parent / ".studio_users.json")
    store.ensure_admin()

    def _assets_dir() -> Path:
        d = colab_ctrl._assets_dir()
        d.mkdir(parents=True, exist_ok=True)
        return d

    def _internal_admin_key() -> str:
        return (colab_ctrl.tts_api_key or "").strip()

    def _keys_sync_secret() -> str:
        env_sec = (os.environ.get("NOVELAGY_KEYS_SYNC_SECRET") or "").strip()
        if env_sec:
            return env_sec
        cfg = _read_json_dict(_assets_dir() / "drama3_config.json")
        return str(cfg.get("vps_keys_sync_secret") or "").strip()

    def _public_tts_origin() -> str:
        env_dom = (os.environ.get("NOVELAGY_TTS_PUBLIC_DOMAIN") or "").strip().rstrip("/")
        if env_dom:
            return env_dom
        cfg = _read_json_dict(_assets_dir() / "drama3_config.json")
        cd = str(cfg.get("custom_domain") or "").strip().rstrip("/")
        if cd:
            return cd if cd.startswith(("http://", "https://")) else f"https://{cd}"
        return "https://tts.nailong.win"

    async def get_current_user(
        request: Request,
        st: str | None = Query(default=None),
    ) -> dict[str, Any]:
        tok = ""
        auth = request.headers.get("authorization") or ""
        if auth.lower().startswith("bearer "):
            tok = auth[7:].strip()
        if not tok and st:
            tok = st.strip()
        user = store.verify_session_token(tok)
        if not user:
            raise HTTPException(status_code=401, detail="请先登录")
        return user

    async def require_admin_user(user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        if user.get("role") != "admin":
            raise HTTPException(status_code=403, detail="仅管理员可执行此操作")
        return user

    # ---------- 辅助：同步管理 Drama 3 ApiKeyStore（在线走内网 API，离线直接读写持久化 api_keys.json） ----------

    def _load_local_keys_list() -> list[dict[str, Any]]:
        p = _assets_dir() / "api_keys.json"
        if not p.is_file():
            return []
        try:
            raw = json.loads(p.read_text(encoding="utf-8"))
            if isinstance(raw, list):
                return [x for x in raw if isinstance(x, dict)]
            if isinstance(raw, dict) and isinstance(raw.get("keys"), list):
                return [x for x in raw["keys"] if isinstance(x, dict)]
        except Exception:
            pass
        return []

    def _save_local_keys_list(items: list[dict[str, Any]]) -> None:
        _write_json_atomic(_assets_dir() / "api_keys.json", {"version": 1, "keys": items}, mode=0o600)

    def _serialize_sync_keys(items: list[dict[str, Any]]) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        for it in items:
            kid = str(it.get("id") or "").strip()
            kval = str(it.get("key") or "").strip()
            if not kid or not kval:
                continue
            role = str(it.get("role") or "tts_only").strip()
            if role not in ("tts_only", "voice_upload"):
                role = "tts_only"
            out.append(
                {
                    "id": kid,
                    "name": str(it.get("name") or kid).strip()[:60],
                    "key": kval,
                    "role": role,
                    "enabled": bool(it.get("enabled", True)),
                }
            )
        return out

    async def _push_keys_to_colab(items: list[dict[str, Any]], *, allow_empty: bool = False) -> bool:
        """VPS 权威 Key 列表发生变更时，即时推送至 Colab POST /v1/admin/keys/sync（超时 5 秒，失败仅记录日志）。"""
        base = colab_ctrl.tts_base_url
        if not base:
            return False
        headers: dict[str, str] = {"Content-Type": "application/json"}
        akey = _internal_admin_key()
        if akey:
            headers["Authorization"] = f"Bearer {akey}"
        ssec = _keys_sync_secret()
        if ssec:
            headers["X-Sync-Secret"] = ssec
        payload = {"keys": _serialize_sync_keys(items), "allow_empty": allow_empty}
        for attempt in range(2):
            try:
                async with httpx.AsyncClient(
                    timeout=httpx.Timeout(connect=5.0, read=5.0, write=5.0, pool=5.0),
                    limits=httpx.Limits(max_keepalive_connections=0),
                ) as client:
                    r = await client.post(f"{base}/v1/admin/keys/sync", headers=headers, json=payload)
                    if r.status_code == 200:
                        return True
                    print(f"[TTSPortal] Key push returned HTTP {r.status_code} (will rely on Colab periodic pull)", flush=True)
                    return False
            except Exception as exc:
                if attempt == 0:
                    await asyncio.sleep(0.3)
                    continue
                print(f"[TTSPortal] Key push skipped/failed (Colab may be offline): {type(exc).__name__}: {exc}", flush=True)
        return False

    async def _upstream_admin_call(method: str, path: str, json_body: dict[str, Any] | None = None, timeout: float = 30.0) -> httpx.Response | None:
        base = colab_ctrl.tts_base_url
        akey = _internal_admin_key()
        if not base or not akey:
            return None
        try:
            async with httpx.AsyncClient(
                timeout=httpx.Timeout(connect=5.0, read=timeout, write=30.0, pool=5.0),
                limits=httpx.Limits(max_keepalive_connections=0),
            ) as client:
                return await client.request(
                    method=method,
                    url=f"{base}/{path.lstrip('/')}",
                    headers={"Authorization": f"Bearer {akey}"},
                    json=json_body,
                )
        except Exception:
            return None

    async def _list_all_drama3_keys() -> list[dict[str, Any]]:
        local = _load_local_keys_list()
        # 旁路查询 Colab 统计的 request_count 与 last_used_at（超时 3 秒，不影响主列表）
        stats_by_id: dict[str, dict[str, Any]] = {}
        resp = await _upstream_admin_call("GET", "/v1/admin/keys", timeout=3.5)
        if resp is not None and resp.status_code == 200:
            remote_items = resp.json().get("keys") or []
            if isinstance(remote_items, list):
                for rk in remote_items:
                    if isinstance(rk, dict) and rk.get("id"):
                        stats_by_id[str(rk["id"])] = rk
        return [
            {
                "id": str(it.get("id") or ""),
                "name": str(it.get("name") or ""),
                "role": str(it.get("role") or "tts_only"),
                "enabled": bool(it.get("enabled", True)),
                "key_preview": _mask_key(str(it.get("key") or it.get("key_preview") or "")),
                "created_at": it.get("created_at", 0),
                "request_count": int((stats_by_id.get(str(it.get("id") or "")) or {}).get("request_count") or it.get("request_count") or 0),
                "last_used_at": (stats_by_id.get(str(it.get("id") or "")) or {}).get("last_used_at") or it.get("last_used_at"),
            }
            for it in local
        ]

    async def _create_drama3_key(name: str, role: str) -> dict[str, Any]:
        kid = "k_" + secrets.token_hex(4)
        secret_val = "sk-d3-" + secrets.token_urlsafe(24)
        rec = {
            "id": kid,
            "name": name,
            "role": role if role in ("tts_only", "voice_upload") else "tts_only",
            "key": secret_val,
            "enabled": True,
            "created_at": time.time(),
            "request_count": 0,
            "last_used_at": None,
        }
        items = _load_local_keys_list()
        items.append(rec)
        _save_local_keys_list(items)
        await _push_keys_to_colab(items, allow_empty=False)
        return {**rec, "key_preview": _mask_key(secret_val)}

    async def _update_drama3_key(key_id: str, payload: dict[str, Any]) -> bool:
        items = _load_local_keys_list()
        found = False
        for it in items:
            if it.get("id") == key_id:
                if "name" in payload and payload["name"] is not None:
                    it["name"] = payload["name"]
                if "enabled" in payload and payload["enabled"] is not None:
                    it["enabled"] = bool(payload["enabled"])
                if "role" in payload and payload["role"] in ("tts_only", "voice_upload"):
                    it["role"] = payload["role"]
                found = True
                break
        if not found:
            return False
        _save_local_keys_list(items)
        await _push_keys_to_colab(items, allow_empty=False)
        return True

    async def _delete_drama3_key(key_id: str) -> None:
        items = _load_local_keys_list()
        new_items = [it for it in items if it.get("id") != key_id]
        if len(new_items) != len(items):
            _save_local_keys_list(new_items)
            await _push_keys_to_colab(new_items, allow_empty=(len(new_items) == 0))

    # ---------- 辅助：扫描沙盒三层声音库（24x7 离线/在线全量可见） ----------

    def _scan_public_voices() -> list[dict[str, Any]]:
        ad = _assets_dir()
        meta = _read_json_dict(ad / "voices_meta.json")
        voices_meta = meta.get("voices") if isinstance(meta.get("voices"), dict) else meta
        found: dict[str, Path] = {}
        for folder in (ad / "drama3_fast", ad / "public_hub", ad):
            if not folder.is_dir():
                continue
            for fp in sorted(folder.glob("*.wav")):
                vid = fp.stem
                if vid not in found:
                    found[vid] = fp
        out: list[dict[str, Any]] = []
        for vid, fp in sorted(found.items()):
            txt_p = fp.with_name(f"{vid}_transcript.txt")
            if not txt_p.is_file():
                txt_p = fp.with_name(f"{vid}.txt")
            tr = txt_p.read_text(encoding="utf-8", errors="replace").strip() if txt_p.is_file() else ""
            m_entry = None
            if isinstance(voices_meta, dict):
                m_entry = voices_meta.get(vid) or voices_meta.get(vid.split("_")[0])
            dname = vid
            owner = ""
            if isinstance(m_entry, dict):
                dname = str(m_entry.get("title") or m_entry.get("name") or m_entry.get("display_name") or vid)
                owner = str(m_entry.get("owner_username") or "")
            elif isinstance(m_entry, str) and m_entry.strip():
                dname = m_entry.strip()
            st = fp.stat()
            out.append(
                {
                    "voice_id": vid,
                    "display_name": dname,
                    "owner_username": owner,
                    "transcript": tr,
                    "duration_sec": _wav_duration(fp),
                    "size_bytes": st.st_size,
                    "updated_at": st.st_mtime,
                }
            )
        return out

    def _scan_private_voices(filter_owner: str | None = None) -> list[dict[str, Any]]:
        priv_dir = _assets_dir() / "private_voices"
        if not priv_dir.is_dir():
            return []
        meta = _read_json_dict(priv_dir / "private_meta.json")
        out: list[dict[str, Any]] = []
        for fp in sorted(priv_dir.glob("*.wav")):
            vid = fp.stem
            m = meta.get(vid) if isinstance(meta.get(vid), dict) else {}
            owner = str(m.get("owner_username") or m.get("owner_name") or "")
            if filter_owner is not None and owner != filter_owner:
                continue
            txt_p = priv_dir / f"{vid}_transcript.txt"
            tr = txt_p.read_text(encoding="utf-8", errors="replace").strip() if txt_p.is_file() else ""
            st = fp.stat()
            out.append(
                {
                    "voice_id": vid,
                    "display_name": str(m.get("display_name") or vid),
                    "owner_username": owner,
                    "transcript": tr,
                    "duration_sec": _wav_duration(fp),
                    "size_bytes": st.st_size,
                    "updated_at": st.st_mtime,
                }
            )
        out.sort(key=lambda x: x["updated_at"], reverse=True)
        return out

    def _scan_pending_voices(filter_owner: str | None = None) -> list[dict[str, Any]]:
        pend_dir = _assets_dir() / "pending_voices"
        if not pend_dir.is_dir():
            return []
        out: list[dict[str, Any]] = []
        for fp in sorted(pend_dir.glob("*.wav")):
            vid = fp.stem
            sub = _read_json_dict(pend_dir / f"{vid}_submission.json")
            owner = str(sub.get("owner_username") or sub.get("submitted_by") or "")
            if filter_owner is not None and owner != filter_owner:
                continue
            txt_p = pend_dir / f"{vid}_transcript.txt"
            tr = txt_p.read_text(encoding="utf-8", errors="replace").strip() if txt_p.is_file() else ""
            st = fp.stat()
            out.append(
                {
                    "voice_id": vid,
                    "display_name": str(sub.get("display_name") or vid),
                    "owner_username": owner,
                    "transcript": tr,
                    "duration_sec": _wav_duration(fp),
                    "size_bytes": st.st_size,
                    "updated_at": st.st_mtime,
                }
            )
        out.sort(key=lambda x: x["updated_at"], reverse=True)
        return out

    # ---------- 内部只读 Key 同步接口（供 Colab 开机与每 60s 定时拉取兜底） ----------

    @studio.get("/internal/drama3-keys")
    async def internal_drama3_keys(request: Request) -> dict[str, Any]:
        expected = _keys_sync_secret()
        provided = (request.headers.get("x-sync-secret") or "").strip()
        if not expected or not provided or not hmac.compare_digest(provided, expected):
            raise HTTPException(status_code=401, detail="Invalid sync secret")
        return {"keys": _serialize_sync_keys(_load_local_keys_list())}

    # ---------- Colab 开机一次性签名音色包高速直拉（256-bit 随机令牌、阅后即焚） ----------

    @studio.get("/internal-bundle/{token}/{part_idx}")
    async def download_one_time_bundle_part(token: str, part_idx: int) -> Response:
        data = colab_ctrl.get_one_time_bundle_part(token, part_idx) if hasattr(colab_ctrl, "get_one_time_bundle_part") else None
        if data is None:
            raise HTTPException(status_code=404, detail="Not Found")
        return Response(content=data, media_type="application/octet-stream")

    # ---------- 门户首页与认证 ----------

    @studio.get("/", response_class=HTMLResponse)
    async def portal_home() -> HTMLResponse:
        rendered = PORTAL_HTML.replace("__TTS_PUBLIC_ORIGIN__", _public_tts_origin())
        return HTMLResponse(
            rendered,
            headers={
                "Cache-Control": "no-store",
                "X-Content-Type-Options": "nosniff",
                "Referrer-Policy": "no-referrer",
            },
        )

    @studio.post("/portal-api/login")
    async def portal_login(req: LoginReq) -> dict[str, Any]:
        user = store.authenticate(req.username, req.password)
        if not user:
            raise HTTPException(status_code=401, detail="账号或密码错误")
        token = store.issue_session_token(user["username"])
        return {"ok": True, "token": token, "user": user}

    @studio.get("/portal-api/me")
    async def portal_me(user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        return {"ok": True, "user": user}

    @studio.post("/portal-api/change-password")
    async def portal_change_password(
        req: ChangePasswordReq,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        if not store.authenticate(user["username"], req.old_password):
            raise HTTPException(status_code=400, detail="原密码不正确")
        try:
            updated = store.set_password(user["username"], req.new_password)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        new_tok = store.issue_session_token(updated["username"])
        return {"ok": True, "token": new_tok, "user": updated}

    @studio.get("/portal-api/status")
    async def portal_status(user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        """只读返回 Colab 是否开机，绝不暴露开关机与余额信息。"""
        del user
        st = await colab_ctrl.get_status()
        pub = _scan_public_voices()
        return {
            "online": bool(st.get("online")),
            "power_state": st.get("power_state", "idle"),
            "gpu_name": st.get("gpu_name", ""),
            "vram_used_mb": st.get("vram_used_mb", 0),
            "vram_total_mb": st.get("vram_total_mb", 0),
            "uptime_sec": st.get("uptime_sec", 0.0),
            "online_voices_count": len(st.get("voices") or []),
            "public_voices_count": len(pub),
        }

    # ---------- 管理员专属：用户管理（禁止自助注册） ----------

    @studio.get("/portal-api/admin/users")
    async def portal_list_users(_admin: dict[str, Any] = Depends(require_admin_user)) -> dict[str, Any]:
        return {"users": store.list_users()}

    @studio.post("/portal-api/admin/users")
    async def portal_create_user(
        req: CreateUserReq,
        _admin: dict[str, Any] = Depends(require_admin_user),
    ) -> dict[str, Any]:
        try:
            created = store.create_user(
                username=req.username,
                password=req.password,
                display_name=req.display_name,
                role="user",
                can_upload_voice=req.can_upload_voice,
                max_keys=req.max_keys,
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {"ok": True, "user": created}

    @studio.patch("/portal-api/admin/users/{username}")
    async def portal_update_user(
        username: str,
        req: UpdateUserReq,
        _admin: dict[str, Any] = Depends(require_admin_user),
    ) -> dict[str, Any]:
        try:
            updated = store.update_user(
                username,
                display_name=req.display_name,
                enabled=req.enabled,
                can_upload_voice=req.can_upload_voice,
                max_keys=req.max_keys,
                new_password=req.new_password,
            )
        except KeyError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {"ok": True, "user": updated}

    @studio.delete("/portal-api/admin/users/{username}")
    async def portal_delete_user(
        username: str,
        _admin: dict[str, Any] = Depends(require_admin_user),
    ) -> dict[str, Any]:
        try:
            removed = store.delete_user(username)
        except KeyError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        for kid in removed.get("key_ids") or []:
            await _delete_drama3_key(kid)
        return {"ok": True, "deleted": removed["username"]}

    # ---------- 个人 / 全站 API Key 自助管理 ----------

    @studio.get("/portal-api/keys")
    async def portal_list_keys(user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        all_keys = await _list_all_drama3_keys()
        if user["role"] == "admin":
            enriched = [{**k, "owner_username": store.find_key_owner(str(k.get("id") or "")) or "admin"} for k in all_keys]
            return {"keys": enriched}
        owned_ids = set(user.get("key_ids") or [])
        mine = [k for k in all_keys if str(k.get("id") or "") in owned_ids]
        return {"keys": mine}

    @studio.post("/portal-api/keys")
    async def portal_create_key(
        req: CreateKeyReq,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        name = (req.name or "").strip()[:48]
        if not name:
            raise HTTPException(status_code=400, detail="请填写 Key 备注名称")
        is_admin = user["role"] == "admin"
        target_owner = user["username"]
        if is_admin and req.owner_username:
            if not store.get_user(req.owner_username):
                raise HTTPException(status_code=404, detail="指定的归属用户不存在")
            target_owner = req.owner_username.strip().lower()

        if not is_admin:
            cur_ids = user.get("key_ids") or []
            if len(cur_ids) >= int(user.get("max_keys") or 5):
                raise HTTPException(status_code=400, detail=f"已达到个人 Key 数量上限（{user['max_keys']} 个）")
            # 普通用户签发的 Key 角色强制锁死为 tts_only，绝不可用于越权登录 /admin
            effective_role = "tts_only"
            effective_name = f"@{user['username']} · {name}"
        else:
            effective_role = req.role if req.role in ("tts_only", "voice_upload") else "tts_only"
            effective_name = name

        entry = await _create_drama3_key(effective_name, effective_role)
        kid = str(entry.get("id") or "")
        if kid:
            store.bind_key_id(target_owner, kid)
        return {"ok": True, "key": entry}

    @studio.patch("/portal-api/keys/{key_id}")
    async def portal_update_key(
        key_id: str,
        req: UpdateKeyReq,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        if user["role"] != "admin" and key_id not in (user.get("key_ids") or []):
            raise HTTPException(status_code=403, detail="无权操作他人的 API Key")
        payload: dict[str, Any] = {}
        if req.name is not None:
            payload["name"] = req.name.strip()[:48]
        if req.enabled is not None:
            payload["enabled"] = bool(req.enabled)
        ok = await _update_drama3_key(key_id, payload)
        if not ok:
            raise HTTPException(status_code=404, detail="未找到该 API Key")
        return {"ok": True}

    @studio.delete("/portal-api/keys/{key_id}")
    async def portal_delete_key(
        key_id: str,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        if user["role"] != "admin" and key_id not in (user.get("key_ids") or []):
            raise HTTPException(status_code=403, detail="无权删除他人的 API Key")
        await _delete_drama3_key(key_id)
        store.unbind_key_id(key_id)
        return {"ok": True}

    # ---------- 三层声音库浏览、试听、上传炼音色、投稿公共库与审核 ----------

    @studio.get("/portal-api/voices")
    async def portal_list_voices(user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        is_admin = user["role"] == "admin"
        return {
            "public": _scan_public_voices(),
            "private": _scan_private_voices(None if is_admin else user["username"]),
            "pending": _scan_pending_voices(None if is_admin else user["username"]),
        }

    @studio.get("/portal-api/voices/audio/{tier}/{voice_id}")
    async def portal_voice_audio(
        tier: str,
        voice_id: str,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> FileResponse:
        if not _VOICE_ID_RE.fullmatch(voice_id):
            raise HTTPException(status_code=400, detail="非法音色 ID")
        ad = _assets_dir()
        target: Path | None = None
        if tier == "public":
            for cand in (ad / "drama3_fast" / f"{voice_id}.wav", ad / "public_hub" / f"{voice_id}.wav", ad / f"{voice_id}.wav"):
                if cand.is_file():
                    target = cand
                    break
        elif tier == "private":
            priv_dir = ad / "private_voices"
            meta = _read_json_dict(priv_dir / "private_meta.json").get(voice_id) or {}
            owner = str(meta.get("owner_username") or "")
            if user["role"] != "admin" and owner != user["username"]:
                raise HTTPException(status_code=403, detail="无权访问他人私有音色")
            cand = priv_dir / f"{voice_id}.wav"
            if cand.is_file():
                target = cand
        elif tier == "pending":
            pend_dir = ad / "pending_voices"
            sub = _read_json_dict(pend_dir / f"{voice_id}_submission.json")
            owner = str(sub.get("owner_username") or "")
            if user["role"] != "admin" and owner != user["username"]:
                raise HTTPException(status_code=403, detail="无权访问该投稿音频")
            cand = pend_dir / f"{voice_id}.wav"
            if cand.is_file():
                target = cand
        else:
            raise HTTPException(status_code=400, detail="无效声音库分类")
        if target is None:
            raise HTTPException(status_code=404, detail="未找到音频文件")
        return FileResponse(str(target), media_type="audio/wav", filename=target.name)

    _REFINE_ID_RE = re.compile(r"^rf_[a-f0-9]{8,24}$")

    def _refine_cache_root() -> Path:
        root = _assets_dir() / ".refine_cache"
        root.mkdir(parents=True, exist_ok=True)
        # 清理超过 1 小时的历史炼制预览缓存，防止占满磁盘
        now = time.time()
        try:
            for item in root.iterdir():
                if not item.is_dir():
                    continue
                try:
                    if now - item.stat().st_mtime > 3600:
                        shutil.rmtree(item, ignore_errors=True)
                except Exception:
                    pass
        except Exception:
            pass
        return root

    async def _commit_wav_to_library(
        src_wav: Path,
        vid: str,
        dname: str,
        effective_target: str,
        final_tr: str,
        duration_sec: float,
        user: dict[str, Any],
    ) -> dict[str, Any]:
        is_admin = user["role"] == "admin"
        pub_list = _scan_public_voices()
        pub_map = {v["voice_id"]: v for v in pub_list}
        if effective_target == "private" and vid in pub_map:
            raise HTTPException(status_code=409, detail=f"音色 ID「{vid}」与公共库重名，请换一个 ID")
        if effective_target == "public_direct" and vid in pub_map:
            existing_owner = str(pub_map[vid].get("owner_username") or "")
            if not is_admin and existing_owner != user["username"]:
                raise HTTPException(status_code=409, detail=f"公共音色 ID「{vid}」已存在，请换一个新的 ID")

        ad = _assets_dir()
        dest_dir = (ad / "private_voices") if effective_target == "private" else (ad / "drama3_fast")
        dest_dir.mkdir(parents=True, exist_ok=True)

        if effective_target == "private":
            meta_p = dest_dir / "private_meta.json"
            meta = _read_json_dict(meta_p)
            existing = meta.get(vid) if isinstance(meta.get(vid), dict) else {}
            if existing and not is_admin and existing.get("owner_username") not in ("", None, user["username"]):
                raise HTTPException(status_code=403, detail=f"私有音色 ID「{vid}」已被其他用户占用")

        wav_path = dest_dir / f"{vid}.wav"
        txt_path = dest_dir / f"{vid}_transcript.txt"
        if src_wav.resolve() != wav_path.resolve():
            shutil.copy2(src_wav, wav_path)
        txt_path.write_text(final_tr + "\n", encoding="utf-8")

        wav_b64 = base64.b64encode(wav_path.read_bytes()).decode("ascii")
        hot_ok = False

        if effective_target == "private":
            meta_p = dest_dir / "private_meta.json"
            meta = _read_json_dict(meta_p)
            meta[vid] = {
                "voice_id": vid,
                "display_name": dname,
                "owner_username": user["username"],
                "updated_at": time.time(),
            }
            _write_json_atomic(meta_p, meta)
            store.bind_private_voice(user["username"], vid)
            r_up = await _upstream_admin_call(
                "POST",
                "/v1/voices/private",
                {"voice_id": vid, "display_name": dname, "transcript": final_tr, "audio_base64": wav_b64, "filename": f"{vid}.wav"},
                timeout=120.0,
            )
            hot_ok = bool(r_up is not None and r_up.status_code in (200, 201))
            if not hot_ok:
                hot_ok = await colab_ctrl._hot_sync_voice_to_colab(vid, wav_path, txt_path, delete=False, subdir="private_voices", sync_meta=False)
            msg = f"私有音色「{dname} ({vid})」入库成功（{duration_sec:.1f}s）" + ("，已热加载立即可用！" if hot_ok else "，已保存！")
        else:
            meta_p = ad / "voices_meta.json"
            meta = _read_json_dict(meta_p)
            meta_entry = {
                "title": dname,
                "name": dname,
                "languages": ["zh"],
                "owner_username": user["username"],
            }
            if isinstance(meta.get("voices"), dict):
                meta["voices"][vid] = meta_entry
            else:
                meta[vid] = meta_entry
            _write_json_atomic(meta_p, meta)
            hot_ok = await colab_ctrl._hot_sync_voice_to_colab(vid, wav_path, txt_path, delete=False, subdir="drama3_fast", sync_meta=True)
            msg = f"公共音色「{dname} ({vid})」发布成功（{duration_sec:.1f}s）" + ("，免审核已热加载全员可用！" if hot_ok else "，已入公共库，下次开机自动加载！")

        return {"ok": True, "voice_id": vid, "display_name": dname, "transcript": final_tr, "hot_reloaded": hot_ok, "message": msg}

    def _run_prepare_wav(
        raw: bytes,
        filename: str,
        out_wav: Path,
        start_sec: float | None,
        end_sec: float | None,
        remove_bgm: bool,
    ) -> tuple[float, bool]:
        inst_dict = getattr(colab_ctrl, "__dict__", {})
        if "_prepare_reference_wav" in inst_dict and "_prepare_reference_wav_ex" not in inst_dict:
            return float(colab_ctrl._prepare_reference_wav(raw, filename, out_wav, start_sec, end_sec)), False
        return colab_ctrl._prepare_reference_wav_ex(
            raw,
            filename,
            out_wav,
            start_sec=start_sec,
            end_sec=end_sec,
            remove_bgm=remove_bgm,
        )

    @studio.post("/portal-api/voices/refine")
    async def portal_refine_voice(
        start_sec: float | None = Query(default=None),
        end_sec: float | None = Query(default=None),
        remove_bgm: bool = Query(default=True),
        transcript: str = Query(default=""),
        file: UploadFile = File(...),
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        """第一步：裁剪音频、可选自动去背景音（UVR5 ONNX）并离线识别台词，生成纯干声试听预览。"""
        is_admin = user["role"] == "admin"
        if not is_admin and not user.get("can_upload_voice", True):
            raise HTTPException(status_code=403, detail="当前账号未开通上传音色权限")

        raw = await file.read()
        if not raw:
            raise HTTPException(status_code=400, detail="上传的音频为空")
        if len(raw) > 80 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="单个音频文件不能超过 80MB")

        refine_id = "rf_" + secrets.token_hex(8)
        rdir = _refine_cache_root() / refine_id
        rdir.mkdir(parents=True, exist_ok=True)
        wav_path = rdir / "refined.wav"
        try:
            duration_sec, vocal_separated = await asyncio.to_thread(
                _run_prepare_wav,
                raw,
                file.filename or "voice.mp3",
                wav_path,
                start_sec,
                end_sec,
                remove_bgm,
            )
            final_tr = (transcript or "").strip()
            if not final_tr:
                final_tr = await asyncio.to_thread(colab_ctrl._transcribe_wav_offline, wav_path)
        except ValueError as exc:
            shutil.rmtree(rdir, ignore_errors=True)
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            shutil.rmtree(rdir, ignore_errors=True)
            raise HTTPException(status_code=500, detail=f"干声炼制或识别台词失败：{exc}") from exc

        meta = {
            "refine_id": refine_id,
            "owner_username": user["username"],
            "duration_sec": round(duration_sec, 2),
            "vocal_separated": bool(vocal_separated),
            "transcript": final_tr,
            "created_at": time.time(),
        }
        _write_json_atomic(rdir / "meta.json", meta)
        return {
            "ok": True,
            "refine_id": refine_id,
            "duration_sec": round(duration_sec, 2),
            "vocal_separated": bool(vocal_separated),
            "transcript": final_tr,
            "audio_url": f"/portal-api/voices/refine/{refine_id}/audio",
        }

    @studio.get("/portal-api/voices/refine/{refine_id}/audio")
    async def portal_refine_audio(
        refine_id: str,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> FileResponse:
        if not _REFINE_ID_RE.fullmatch(refine_id):
            raise HTTPException(status_code=400, detail="非法的预览 ID")
        rdir = _refine_cache_root() / refine_id
        meta = _read_json_dict(rdir / "meta.json")
        wav_path = rdir / "refined.wav"
        if not meta or not wav_path.is_file():
            raise HTTPException(status_code=404, detail="干声试听预览已过期，请重新炼制")
        if user["role"] != "admin" and meta.get("owner_username") != user["username"]:
            raise HTTPException(status_code=403, detail="无权访问他人的试听预览")
        return FileResponse(str(wav_path), media_type="audio/wav", filename=f"{refine_id}.wav")

    @studio.post("/portal-api/voices/commit")
    async def portal_commit_refined_voice(
        req: CommitRefinedVoiceReq,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        """第二步：用户试听纯干声并核对台词确认后，直接保存入库并热同步至在线 Colab。"""
        is_admin = user["role"] == "admin"
        if not is_admin and not user.get("can_upload_voice", True):
            raise HTTPException(status_code=403, detail="当前账号未开通上传音色权限")
        if not _REFINE_ID_RE.fullmatch(req.refine_id.strip()):
            raise HTTPException(status_code=400, detail="非法的预览 ID")

        vid = req.voice_id.strip()
        if not _VOICE_ID_RE.fullmatch(vid):
            raise HTTPException(status_code=400, detail="音色 ID 仅支持 1~48 位字母、数字、下划线或短横线")
        effective_target = "public_direct" if req.target in ("public_direct", "public_submit") else req.target
        if effective_target not in ("private", "public_direct"):
            raise HTTPException(status_code=400, detail="无效保存目标")

        rdir = _refine_cache_root() / req.refine_id.strip()
        meta = _read_json_dict(rdir / "meta.json")
        wav_path = rdir / "refined.wav"
        if not meta or not wav_path.is_file():
            raise HTTPException(status_code=404, detail="干声预览已过期或不存在，请重新炼制")
        if not is_admin and meta.get("owner_username") != user["username"]:
            raise HTTPException(status_code=403, detail="无权提交他人的干声预览")

        final_tr = (req.transcript or meta.get("transcript") or "").strip()
        if not final_tr:
            raise HTTPException(status_code=400, detail="参考台词不能为空")
        dname = (req.display_name or vid).strip()[:40]
        duration_sec = float(meta.get("duration_sec") or _wav_duration(wav_path))

        res = await _commit_wav_to_library(wav_path, vid, dname, effective_target, final_tr, duration_sec, user)
        shutil.rmtree(rdir, ignore_errors=True)
        return res

    @studio.post("/portal-api/voices/upload")
    async def portal_upload_voice(
        voice_id: str = Query(...),
        display_name: str = Query(default=""),
        target: str = Query(default="public_direct"),
        transcript: str = Query(default=""),
        start_sec: float | None = Query(default=None),
        end_sec: float | None = Query(default=None),
        remove_bgm: bool = Query(default=True),
        file: UploadFile = File(...),
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        is_admin = user["role"] == "admin"
        if not is_admin and not user.get("can_upload_voice", True):
            raise HTTPException(status_code=403, detail="当前账号未开通上传音色权限")
        vid = voice_id.strip()
        if not _VOICE_ID_RE.fullmatch(vid):
            raise HTTPException(status_code=400, detail="音色 ID 仅支持 1~48 位字母、数字、下划线或短横线")
        # 公共库上传免审核：public_submit 与 public_direct 均直接写入公共库立即生效
        effective_target = "public_direct" if target in ("public_direct", "public_submit") else target
        if effective_target not in ("private", "public_direct"):
            raise HTTPException(status_code=400, detail="无效保存目标")

        raw = await file.read()
        if not raw:
            raise HTTPException(status_code=400, detail="上传的音频为空")
        if len(raw) > 80 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="单个音频文件不能超过 80MB")

        tmp_id = "up_" + secrets.token_hex(6)
        tdir = _refine_cache_root() / tmp_id
        tdir.mkdir(parents=True, exist_ok=True)
        tmp_wav = tdir / f"{vid}.wav"
        try:
            duration_sec, _ = await asyncio.to_thread(
                _run_prepare_wav,
                raw,
                file.filename or "voice.mp3",
                tmp_wav,
                start_sec,
                end_sec,
                remove_bgm,
            )
            final_tr = (transcript or "").strip()
            if not final_tr:
                final_tr = await asyncio.to_thread(colab_ctrl._transcribe_wav_offline, tmp_wav)
            dname = (display_name or vid).strip()[:40]
            return await _commit_wav_to_library(tmp_wav, vid, dname, effective_target, final_tr, duration_sec, user)
        except HTTPException:
            raise
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            raise HTTPException(status_code=500, detail=f"炼制或识别台词失败：{exc}") from exc
        finally:
            shutil.rmtree(tdir, ignore_errors=True)

    @studio.patch("/portal-api/voices/{tier}/{voice_id}")
    async def portal_rename_voice(
        tier: str,
        voice_id: str,
        req: RenameVoiceReq,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        """修改音色的 ID 名和中文显示名，同步重命名磁盘文件、更新元数据并热重载在线 Colab。"""
        if tier not in ("public", "private"):
            raise HTTPException(status_code=400, detail="仅支持修改 public 或 private 音色")
        if not _VOICE_ID_RE.fullmatch(voice_id):
            raise HTTPException(status_code=400, detail="原音色 ID 格式非法")

        new_id = (req.new_voice_id if req.new_voice_id is not None else voice_id).strip()
        if not _VOICE_ID_RE.fullmatch(new_id):
            raise HTTPException(status_code=400, detail="新音色 ID 仅支持 1~48 位字母、数字、下划线或短横线")
        is_admin = user["role"] == "admin"
        ad = _assets_dir()

        if tier == "private":
            priv_dir = ad / "private_voices"
            meta_p = priv_dir / "private_meta.json"
            meta = _read_json_dict(meta_p)
            src_wav = priv_dir / f"{voice_id}.wav"
            if not src_wav.is_file():
                raise HTTPException(status_code=404, detail="未找到该私有音色")
            old_m = meta.get(voice_id) if isinstance(meta.get(voice_id), dict) else {}
            owner = str(old_m.get("owner_username") or "")
            if not is_admin and owner != user["username"]:
                raise HTTPException(status_code=403, detail="无权修改他人的私有音色")

            if new_id != voice_id:
                pub_ids = {v["voice_id"] for v in _scan_public_voices()}
                if new_id in pub_ids or (priv_dir / f"{new_id}.wav").is_file():
                    raise HTTPException(status_code=409, detail=f"目标音色 ID「{new_id}」已被占用，请换一个")
                dst_wav = priv_dir / f"{new_id}.wav"
                os.replace(src_wav, dst_wav)
                for src_name, dst_name in (
                    (f"{voice_id}_transcript.txt", f"{new_id}_transcript.txt"),
                    (f"{voice_id}.txt", f"{new_id}.txt"),
                ):
                    if (priv_dir / src_name).is_file():
                        os.replace(priv_dir / src_name, priv_dir / dst_name)
                store.unbind_private_voice(voice_id)
                if owner:
                    store.bind_private_voice(owner, new_id)
            else:
                dst_wav = src_wav

            dst_txt = priv_dir / f"{new_id}_transcript.txt"
            if not dst_txt.is_file():
                dst_txt = priv_dir / f"{new_id}.txt"
            new_dname = (req.display_name if req.display_name is not None else str(old_m.get("display_name") or new_id)).strip()[:40] or new_id
            if new_id != voice_id and voice_id in meta:
                del meta[voice_id]
            meta[new_id] = {
                "voice_id": new_id,
                "display_name": new_dname,
                "owner_username": owner or user["username"],
                "updated_at": time.time(),
            }
            _write_json_atomic(meta_p, meta)

            hot_ok = await colab_ctrl._hot_sync_voice_to_colab(
                new_id,
                dst_wav,
                dst_txt if dst_txt.is_file() else None,
                delete=False,
                subdir="private_voices",
                delete_voice_ids=[voice_id] if new_id != voice_id else None,
                sync_meta=False,
            )
            return {
                "ok": True,
                "voice_id": new_id,
                "display_name": new_dname,
                "hot_reloaded": hot_ok,
                "message": f"私有音色已更新为「{new_dname} ({new_id})」" + ("并已热生效" if hot_ok else ""),
            }

        # tier == "public"
        src_folder: Path | None = None
        src_sub = ""
        for sub_name, folder in (("drama3_fast", ad / "drama3_fast"), ("public_hub", ad / "public_hub"), ("", ad)):
            if (folder / f"{voice_id}.wav").is_file():
                src_folder = folder
                src_sub = sub_name
                break
        if src_folder is None:
            raise HTTPException(status_code=404, detail="未找到该公共音色")

        meta_p = ad / "voices_meta.json"
        meta = _read_json_dict(meta_p)
        container = meta["voices"] if isinstance(meta.get("voices"), dict) else meta
        old_entry = container.get(voice_id)
        old_owner = str(old_entry.get("owner_username") or "") if isinstance(old_entry, dict) else ""
        if not is_admin and old_owner != user["username"]:
            raise HTTPException(status_code=403, detail="仅管理员或该音色上传者可修改公共音色")

        src_wav = src_folder / f"{voice_id}.wav"
        if new_id != voice_id:
            pub_ids = {v["voice_id"] for v in _scan_public_voices()}
            if new_id in pub_ids:
                raise HTTPException(status_code=409, detail=f"目标公共音色 ID「{new_id}」已存在，请换一个")
            dst_wav = src_folder / f"{new_id}.wav"
            os.replace(src_wav, dst_wav)
            for src_name, dst_name in (
                (f"{voice_id}_transcript.txt", f"{new_id}_transcript.txt"),
                (f"{voice_id}.txt", f"{new_id}.txt"),
            ):
                if (src_folder / src_name).is_file():
                    os.replace(src_folder / src_name, src_folder / dst_name)
        else:
            dst_wav = src_wav

        dst_txt = src_folder / f"{new_id}_transcript.txt"
        if not dst_txt.is_file():
            dst_txt = src_folder / f"{new_id}.txt"

        old_dname = (
            str(old_entry.get("title") or old_entry.get("name") or voice_id)
            if isinstance(old_entry, dict)
            else (old_entry.strip() if isinstance(old_entry, str) and old_entry.strip() else voice_id)
        )
        new_dname = (req.display_name if req.display_name is not None else old_dname).strip()[:40] or new_id
        new_entry: dict[str, Any] = dict(old_entry) if isinstance(old_entry, dict) else {"languages": ["zh"]}
        new_entry["title"] = new_dname
        new_entry["name"] = new_dname
        if old_owner:
            new_entry["owner_username"] = old_owner
        if new_id != voice_id and voice_id in container:
            del container[voice_id]
        container[new_id] = new_entry
        _write_json_atomic(meta_p, meta)

        hot_ok = await colab_ctrl._hot_sync_voice_to_colab(
            new_id,
            dst_wav,
            dst_txt if dst_txt.is_file() else None,
            delete=False,
            subdir=src_sub,
            delete_voice_ids=[voice_id] if new_id != voice_id else None,
            sync_meta=True,
        )
        return {
            "ok": True,
            "voice_id": new_id,
            "display_name": new_dname,
            "hot_reloaded": hot_ok,
            "message": f"公共音色已更新为「{new_dname} ({new_id})」" + ("并已热生效" if hot_ok else ""),
        }

    @studio.post("/portal-api/voices/private/{voice_id}/submit-public")
    async def portal_submit_private_to_public(
        voice_id: str,
        req: SubmitPublicReq,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        """将私有音色免审核直接发布到公共声音库并热重载全员生效。"""
        if not _VOICE_ID_RE.fullmatch(voice_id):
            raise HTTPException(status_code=400, detail="非法音色 ID")
        ad = _assets_dir()
        priv_dir = ad / "private_voices"
        src_wav = priv_dir / f"{voice_id}.wav"
        src_txt = priv_dir / f"{voice_id}_transcript.txt"
        if not src_wav.is_file():
            raise HTTPException(status_code=404, detail="未找到该私有音色")
        meta = _read_json_dict(priv_dir / "private_meta.json").get(voice_id) or {}
        if user["role"] != "admin" and str(meta.get("owner_username") or "") != user["username"]:
            raise HTTPException(status_code=403, detail="只能发布自己的私有音色")

        pub_ids = {v["voice_id"] for v in _scan_public_voices()}
        if voice_id in pub_ids and user["role"] != "admin":
            raise HTTPException(status_code=409, detail=f"公共库已存在同名 ID「{voice_id}」，请先改名后再发布")

        fast_dir = ad / "drama3_fast"
        fast_dir.mkdir(parents=True, exist_ok=True)
        dst_wav = fast_dir / f"{voice_id}.wav"
        dst_txt = fast_dir / f"{voice_id}_transcript.txt"
        shutil.copy2(src_wav, dst_wav)
        tr = src_txt.read_text(encoding="utf-8", errors="replace").strip() if src_txt.is_file() else ""
        dst_txt.write_text(tr + "\n", encoding="utf-8")
        dname = (req.display_name or meta.get("display_name") or voice_id).strip()[:40]

        meta_p = ad / "voices_meta.json"
        vmeta = _read_json_dict(meta_p)
        v_entry = {"title": dname, "name": dname, "languages": ["zh"], "owner_username": user["username"]}
        if isinstance(vmeta.get("voices"), dict):
            vmeta["voices"][voice_id] = v_entry
        else:
            vmeta[voice_id] = v_entry
        _write_json_atomic(meta_p, vmeta)

        hot_ok = await colab_ctrl._hot_sync_voice_to_colab(
            voice_id, dst_wav, dst_txt, delete=False, subdir="drama3_fast", sync_meta=True
        )
        return {"ok": True, "voice_id": voice_id, "display_name": dname, "hot_reloaded": hot_ok}

    @studio.delete("/portal-api/voices/private/{voice_id}")
    async def portal_delete_private_voice(
        voice_id: str,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        if not _VOICE_ID_RE.fullmatch(voice_id):
            raise HTTPException(status_code=400, detail="非法音色 ID")
        priv_dir = _assets_dir() / "private_voices"
        meta_p = priv_dir / "private_meta.json"
        meta = _read_json_dict(meta_p)
        m = meta.get(voice_id) if isinstance(meta.get(voice_id), dict) else {}
        if user["role"] != "admin" and str(m.get("owner_username") or "") != user["username"]:
            raise HTTPException(status_code=403, detail="只能删除自己名下的私有音色")
        for fn in (f"{voice_id}.wav", f"{voice_id}_transcript.txt", f"{voice_id}.txt"):
            (priv_dir / fn).unlink(missing_ok=True)
        if voice_id in meta:
            del meta[voice_id]
            _write_json_atomic(meta_p, meta)
        store.unbind_private_voice(voice_id)
        await _upstream_admin_call("DELETE", f"/v1/voices/private/{voice_id}")
        return {"ok": True}

    @studio.post("/portal-api/admin/pending/{voice_id}/approve")
    async def portal_approve_pending(
        voice_id: str,
        _admin: dict[str, Any] = Depends(require_admin_user),
    ) -> dict[str, Any]:
        if not _VOICE_ID_RE.fullmatch(voice_id):
            raise HTTPException(status_code=400, detail="非法音色 ID")
        ad = _assets_dir()
        pend_dir = ad / "pending_voices"
        src_wav = pend_dir / f"{voice_id}.wav"
        src_txt = pend_dir / f"{voice_id}_transcript.txt"
        src_sub = pend_dir / f"{voice_id}_submission.json"
        if not src_wav.is_file():
            raise HTTPException(status_code=404, detail="未找到该待审核投稿")
        sub = _read_json_dict(src_sub)
        dname = str(sub.get("display_name") or voice_id)

        fast_dir = ad / "drama3_fast"
        fast_dir.mkdir(parents=True, exist_ok=True)
        dst_wav = fast_dir / f"{voice_id}.wav"
        dst_txt = fast_dir / f"{voice_id}_transcript.txt"
        shutil.move(str(src_wav), str(dst_wav))
        if src_txt.is_file():
            shutil.move(str(src_txt), str(dst_txt))
        src_sub.unlink(missing_ok=True)

        meta_p = ad / "voices_meta.json"
        meta = _read_json_dict(meta_p)
        if isinstance(meta.get("voices"), dict):
            meta["voices"][voice_id] = {"name": dname, "lang": "zh"}
        else:
            meta[voice_id] = {"name": dname, "lang": "zh"}
        _write_json_atomic(meta_p, meta)

        r_ap = await _upstream_admin_call("POST", f"/v1/admin/voices/pending/{voice_id}/approve", timeout=120.0)
        if r_ap is None or r_ap.status_code != 200:
            await colab_ctrl._hot_sync_voice_to_colab(voice_id, dst_wav, dst_txt if dst_txt.is_file() else None, delete=False)
        return {"ok": True, "voice_id": voice_id}

    @studio.delete("/portal-api/admin/pending/{voice_id}")
    async def portal_reject_pending(
        voice_id: str,
        _admin: dict[str, Any] = Depends(require_admin_user),
    ) -> dict[str, Any]:
        if not _VOICE_ID_RE.fullmatch(voice_id):
            raise HTTPException(status_code=400, detail="非法音色 ID")
        pend_dir = _assets_dir() / "pending_voices"
        for fn in (f"{voice_id}.wav", f"{voice_id}_transcript.txt", f"{voice_id}_submission.json"):
            (pend_dir / fn).unlink(missing_ok=True)
        await _upstream_admin_call("DELETE", f"/v1/admin/voices/pending/{voice_id}")
        return {"ok": True}

    @studio.delete("/portal-api/admin/public/{voice_id}")
    async def portal_delete_public(
        voice_id: str,
        _admin: dict[str, Any] = Depends(require_admin_user),
    ) -> dict[str, Any]:
        if not _VOICE_ID_RE.fullmatch(voice_id):
            raise HTTPException(status_code=400, detail="非法音色 ID")
        ad = _assets_dir()
        for folder in (ad / "drama3_fast", ad / "public_hub", ad):
            for fn in (f"{voice_id}.wav", f"{voice_id}_transcript.txt", f"{voice_id}.txt"):
                (folder / fn).unlink(missing_ok=True)
        await colab_ctrl._hot_sync_voice_to_colab(voice_id, None, None, delete=True)
        return {"ok": True}

    @studio.post("/portal-api/tts-preview")
    async def portal_tts_preview(
        req: TTSPreviewReq,
        _user: dict[str, Any] = Depends(get_current_user),
    ) -> Response:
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
        if _internal_admin_key():
            headers["Authorization"] = f"Bearer {_internal_admin_key()}"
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

    # ---------- 高危宿主机运维与关机接口永远 403 ----------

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

    # ---------- 白名单透明反代至沙盒内网 Drama 3（强制剥离访客 IP 头） ----------

    async def _proxy_to_drama3(
        request: Request,
        upstream_path: str,
        *,
        trigger_backup_on_success: bool = False,
        read_timeout: float = 120.0,
    ) -> Response:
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
            return JSONResponse(status_code=503, content={"detail": "Colab TTS 当前未开机，请稍后再试"})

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

    @studio.get("/admin")
    @studio.get("/admin/")
    async def proxy_admin_console(request: Request) -> Response:
        return await _proxy_to_drama3(request, request.url.path)

    @studio.get("/v1/auth/me")
    @studio.api_route("/v1/admin/keys", methods=["GET", "POST"])
    async def proxy_auth_and_keys(request: Request) -> Response:
        return await _proxy_to_drama3(request, request.url.path, trigger_backup_on_success=(request.method != "GET"))

    @studio.api_route("/v1/admin/keys/{key_id}", methods=["PATCH", "DELETE"])
    async def proxy_key_item(request: Request, key_id: str) -> Response:
        del key_id
        return await _proxy_to_drama3(request, request.url.path, trigger_backup_on_success=True)

    @studio.get("/v1/voices/library")
    @studio.get("/v1/admin/voices/temp")
    async def proxy_voice_library_read(request: Request) -> Response:
        return await _proxy_to_drama3(request, request.url.path)

    @studio.post("/v1/voices/private")
    @studio.post("/v1/voices/submit-public")
    @studio.post("/v1/voices/sync-public")
    async def proxy_voice_library_write(request: Request) -> Response:
        return await _proxy_to_drama3(request, request.url.path, trigger_backup_on_success=True, read_timeout=240.0)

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
        return await _proxy_to_drama3(request, request.url.path, trigger_backup_on_success=True, read_timeout=180.0)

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
