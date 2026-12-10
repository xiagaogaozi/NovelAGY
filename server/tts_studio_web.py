"""独立的 Drama 3 TTS 账号分权门户与安全推理网关（供 Cloudflare Tunnel / https://tts.nailong.win 挂载）。

核心安全与分权架构：
1. 统一账号密码登录入口（/）：禁止自助注册，仅管理员可开号；管理员管理全站用户/Key/公共库，普通用户仅操作个人 tts_only Key 与个人/公共音色；
2. 凭证完全隔离：网页登录密码、底层 admin_key、用户个人 TTS API Key 互不泄漏；
3. 宿主机隐私红线：高危运维与关机路由一律 403，转发至 Colab 时剥离全部访客 IP 请求头。
"""
from __future__ import annotations

import asyncio, base64, hmac, json, os, re, secrets, shutil, time, wave
from contextlib import suppress
from pathlib import Path
from typing import Any

import httpx
from fastapi import Depends, FastAPI, File, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, Response
from pydantic import BaseModel

from colab_controller import ColabController
from studio_auth import StudioUserStore

_VOICE_ID_RE = re.compile(r"^[a-zA-Z0-9_-]{1,48}$")
_REFINE_ID_RE = re.compile(r"^rf_[a-f0-9]{8,24}$")
_STRIP_REQ_HDRS = frozenset({
    "host", "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailers",
    "transfer-encoding", "upgrade", "content-length", "cf-connecting-ip", "cf-connecting-ipv6", "cf-ipcountry",
    "cf-ray", "cf-visitor", "cf-worker", "true-client-ip", "x-forwarded-for", "x-forwarded-host",
    "x-forwarded-proto", "x-real-ip", "forwarded",
})
_STRIP_RESP_HDRS = frozenset({"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailers", "transfer-encoding", "upgrade", "content-length"})
_BLOCKED_ADMIN_PATHS = (
    "/v1/admin/reload-server", "/v1/admin/logs", "/v1/admin/config", "/v1/admin/queue/clear",
    "/v1/admin/cache/clear", "/v1/admin/cache/warmup", "/v1/admin/status", "/v1/admin/shutdown", "/v1/admin/voices/reload",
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


# 单套数据驱动门户模板（按 role 自动切换管理员/普通用户模块，保留全部交互与视觉风格）
PORTAL_HTML = """<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8" /><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover" />
<title>Drama 3 TTS 门户控制台</title>
<style>
  :root{--bg:#0c0d10;--s:#15161b;--e:#1e2028;--bd:#2a2d38;--tx:#f3f4f6;--mu:#9ca3af;--ac:#3b82f6;--ach:#2563eb;--r:14px}
  *{box-sizing:border-box}html,body{margin:0;padding:0;background:var(--bg);color:var(--tx);font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","PingFang SC","Microsoft YaHei",sans-serif;line-height:1.5}
  .wrap{max-width:980px;margin:0 auto;padding:18px 16px 64px}.hidden{display:none!important}
  .header,.card-title,.item-head,.dual-range-head,.step-header{display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap}
  .header{margin-bottom:16px}.brand{display:flex;align-items:center;gap:11px}
  .logo{width:38px;height:38px;border-radius:11px;background:linear-gradient(135deg,#3b82f6,#8b5cf6);display:flex;align-items:center;justify-content:center;font-weight:800;font-size:15px;color:#fff}
  .brand h1{margin:0;font-size:18px}.brand p{margin:0;font-size:12px;color:var(--mu)}
  .card{background:var(--s);border:1px solid var(--bd);border-radius:var(--r);padding:18px;margin-bottom:16px}
  .card-title{margin:0 0 14px;font-size:15px;font-weight:600}.tabs,.row{display:flex;gap:8px;flex-wrap:wrap;align-items:center}.tabs{margin-bottom:16px}
  .tab{border:1px solid var(--bd);background:var(--s);color:var(--mu);padding:8px 14px;border-radius:10px;font-size:13px;font-weight:600;cursor:pointer}.tab.active{background:var(--ac);border-color:var(--ac);color:#fff}
  .badge{display:inline-flex;align-items:center;gap:6px;padding:3px 10px;border-radius:999px;font-size:12px;font-weight:600;background:var(--e);color:var(--mu)}
  .badge.online{background:rgba(34,197,94,.16);color:#4ade80}.badge.starting{background:rgba(245,158,11,.16);color:#fbbf24}.badge.offline{background:rgba(148,163,184,.15);color:#a1a1aa}
  .badge.admin{background:rgba(139,92,246,.18);color:#c4b5fd}.badge.user{background:rgba(59,130,246,.16);color:#93c5fd}.dot{width:7px;height:7px;border-radius:50%;background:currentColor}
  .grid-2{display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:12px}.grid-stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px;margin-top:12px}
  .stat,.endpoint-card,.item-box,.dual-range-box{background:var(--e);border:1px solid var(--bd);border-radius:12px;padding:12px 14px}.stat{border:none;padding:10px 12px}.stat .k{font-size:11px;color:var(--mu)}.stat .v{font-size:14px;font-weight:600;margin-top:2px}
  .endpoint-card h3{margin:0 0 8px;font-size:13px;color:#e2e8f0}.ep-row{display:flex;align-items:center;justify-content:space-between;gap:8px;background:rgba(0,0,0,.28);border-radius:8px;padding:7px 10px;margin-bottom:6px;font-family:ui-monospace,Menlo,monospace;font-size:12px;color:#cbd5e1;word-break:break-all}
  .field{display:flex;flex-direction:column;gap:6px;margin-bottom:12px;flex:1;min-width:140px}label{font-size:12px;color:var(--mu);font-weight:500}
  input[type=text],input[type=password],input[type=number],select,textarea{width:100%;background:var(--e);color:var(--tx);border:1px solid var(--bd);border-radius:10px;padding:10px 12px;font-size:14px;outline:none}
  input:focus,select:focus,textarea:focus{border-color:var(--ac)}textarea{resize:vertical;min-height:60px;font-family:inherit}
  .btn{display:inline-flex;align-items:center;justify-content:center;gap:6px;border:none;border-radius:9px;padding:9px 15px;font-size:13px;font-weight:600;cursor:pointer;background:var(--ac);color:#fff}.btn:hover{background:var(--ach)}.btn:disabled{opacity:.5;cursor:not-allowed}
  .btn-ghost{background:var(--e);color:var(--tx);border:1px solid var(--bd);padding:6px 11px;font-size:12px}.btn-ok{background:rgba(34,197,94,.18);color:#4ade80;border:1px solid rgba(34,197,94,.35);padding:6px 11px;font-size:12px}.btn-danger{background:rgba(239,68,68,.16);color:#f87171;border:1px solid rgba(239,68,68,.3);padding:6px 11px;font-size:12px}
  .hint{font-size:12px;color:var(--mu)}.mono{font-family:ui-monospace,Menlo,monospace}.msg{padding:10px 12px;border-radius:10px;font-size:13px;margin-top:10px;display:none;word-break:break-word}.msg.ok{display:block;background:rgba(34,197,94,.14);color:#86efac;border:1px solid rgba(34,197,94,.3)}.msg.err{display:block;background:rgba(239,68,68,.14);color:#fca5a5;border:1px solid rgba(239,68,68,.3)}
  .key-reveal{margin-top:12px;padding:12px;border-radius:10px;background:rgba(34,197,94,.12);border:1px solid rgba(34,197,94,.35)}.key-code{font-family:ui-monospace,Menlo,monospace;font-size:13px;color:#bbf7d0;word-break:break-all;margin:6px 0}
  .item-box{margin-bottom:10px}.transcript{font-size:12.5px;color:#d1d5db;background:rgba(0,0,0,.24);border-radius:8px;padding:7px 10px;margin:6px 0 8px;word-break:break-word}audio{width:100%;height:34px;border-radius:8px}
  .file-drop{border:1.5px dashed var(--bd);border-radius:12px;padding:18px 16px;text-align:center;cursor:pointer;background:rgba(255,255,255,.015);margin-bottom:12px}.file-drop:hover,.file-drop.dragover{border-color:var(--ac);background:rgba(59,130,246,.12)}
  .dual-range{position:relative;height:28px;display:flex;align-items:center;user-select:none}.dual-track{position:absolute;left:0;right:0;height:6px;border-radius:999px;background:rgba(148,163,184,.22);pointer-events:none}.dual-fill{position:absolute;height:6px;border-radius:999px;background:linear-gradient(90deg,#3b82f6,#60a5fa);pointer-events:none}
  .dual-range input[type=range]{position:absolute;left:0;right:0;width:100%;margin:0;appearance:none;-webkit-appearance:none;background:transparent;pointer-events:none;height:28px;padding:0;border:none}
  .dual-range input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;width:18px;height:18px;border-radius:50%;background:#fff;border:2.5px solid var(--ac);cursor:grab;pointer-events:auto}
  .step-panel{border:1px solid rgba(34,197,94,.45);border-radius:12px;padding:14px;background:rgba(34,197,94,.06);margin-top:12px}.chk-row{display:inline-flex;align-items:center;gap:8px;cursor:pointer;font-size:13px;color:var(--tx)}
  .login-wrap{min-height:100vh;display:flex;align-items:center;justify-content:center;padding:20px}.login-card,.modal-card{width:100%;max-width:400px}
  .table-wrap{overflow-x:auto}table{width:100%;border-collapse:collapse;font-size:13px}th,td{text-align:left;padding:10px 8px;border-bottom:1px solid var(--bd)}th{color:var(--mu);font-size:12px}
  .modal-mask{position:fixed;inset:0;background:rgba(0,0,0,.65);display:flex;align-items:center;justify-content:center;padding:16px;z-index:99}
</style></head><body>
<div id="loginView" class="login-wrap"><div class="card login-card">
  <div class="brand" style="margin-bottom:18px"><div class="logo">D3</div><div><h1>Drama 3 TTS 门户</h1><p>请使用管理员或已开通的个人账号登录</p></div></div>
  <form id="loginForm"><div class="field"><label>账号</label><input id="loginUser" type="text" placeholder="输入用户名" autocomplete="username" required /></div><div class="field"><label>密码</label><input id="loginPass" type="password" placeholder="输入密码" autocomplete="current-password" required /></div><button id="loginBtn" class="btn" type="submit" style="width:100%">登录</button><div id="loginMsg" class="msg"></div></form>
  <p class="hint" style="margin:14px 0 0;text-align:center">本站不开放自助注册，账号由管理员统一发放。</p>
</div></div>
<div id="appView" class="wrap hidden">
  <div class="header"><div class="brand"><div class="logo">D3</div><div><div class="row"><h1 id="headerTitle">Drama 3 TTS</h1><span id="roleBadge" class="badge user">用户</span></div><p id="headerSub"></p></div></div>
    <div class="row"><span id="statusBadge" class="badge offline"><span class="dot"></span>检测中...</span><button class="btn btn-ghost" onclick="refreshAll()">刷新</button><button class="btn btn-ghost" onclick="toggleModal('pwdModal',true)">修改密码</button><button class="btn btn-ghost" onclick="logout()">退出登录</button></div>
  </div>
  <div class="tabs" id="navTabs">
    <button class="tab active" data-tab="overview" onclick="switchTab('overview')">接入与 API Key</button>
    <button class="tab" data-tab="voices" onclick="switchTab('voices')">声音库与上传</button>
    <button class="tab hidden" id="tabBtnPending" data-tab="pending" onclick="switchTab('pending')">公共库审核 <span id="pendingCountTag"></span></button>
    <button class="tab hidden" id="tabBtnUsers" data-tab="users" onclick="switchTab('users')">用户管理（管理员）</button>
  </div>
  <section id="panel-overview">
    <div class="card"><div class="card-title"><span>TTS 接口接入地址（同时兼容 Fish Studio 与 OpenAI）</span><span id="colabMetaHint" class="hint"></span></div>
      <div class="grid-2">
        <div class="endpoint-card"><h3>Fish Studio 兼容接口（NovelAGY / Fish 客户端 · CF 直连）</h3><div class="ep-row"><span id="epFishBase"></span><button class="btn btn-ghost" onclick="copyText(TTS_ORIGIN)">复制</button></div><div class="ep-row"><span id="epFishTts"></span><button class="btn btn-ghost" onclick="copyText(TTS_ORIGIN+'/v1/tts')">复制</button></div><div class="hint">鉴权头：<span class="mono">Authorization: Bearer &lt;API Key&gt;</span>；参数 <span class="mono">reference_id</span> 填音色 ID。</div></div>
        <div class="endpoint-card"><h3>OpenAI 兼容接口（SillyTavern 酒馆 / 通用客户端 · CF 直连）</h3><div class="ep-row"><span id="epOpenaiBase"></span><button class="btn btn-ghost" onclick="copyText(TTS_ORIGIN+'/v1')">复制</button></div><div class="ep-row"><span id="epOpenaiSpeech"></span><button class="btn btn-ghost" onclick="copyText(TTS_ORIGIN+'/v1/audio/speech')">复制</button></div><div class="hint">鉴权头：<span class="mono">Authorization: Bearer &lt;API Key&gt;</span>；参数 <span class="mono">voice</span> 填音色 ID。</div></div>
      </div>
      <div class="grid-stats"><div class="stat"><div class="k">Colab 服务状态（只读）</div><div id="statOnline" class="v">-</div></div><div class="stat"><div class="k">GPU 型号</div><div id="statGpu" class="v">-</div></div><div class="stat"><div class="k">显存占用</div><div id="statVram" class="v">-</div></div><div class="stat"><div class="k">已加载音色</div><div id="statVoiceCount" class="v">-</div></div></div>
    </div>
    <div class="card"><div class="card-title"><span id="keysCardTitle">我的 API Key</span><span id="keysLimitHint" class="hint"></span></div>
      <form id="createKeyForm" class="row" style="align-items:flex-end"><div class="field" style="flex:2;margin-bottom:0"><label>Key 备注名</label><input id="newKeyName" type="text" placeholder="例如：我的手机 / 酒馆专用" required /></div><div id="adminKeyRoleWrap" class="field hidden" style="flex:1;margin-bottom:0"><label>权限角色</label><select id="newKeyRole"><option value="tts_only">仅限 TTS (tts_only)</option><option value="voice_upload">TTS + 声音上传 (voice_upload)</option></select></div><button id="createKeyBtn" class="btn" type="submit">生成新 Key</button></form>
      <div id="newKeyReveal" class="key-reveal hidden"><div style="font-size:13px;font-weight:600;color:#86efac">新 API Key 已生成（明文仅显示本次，请立即复制保存）：</div><div id="newKeyPlain" class="key-code"></div><button class="btn btn-ok" onclick="copyText($('newKeyPlain').textContent)">复制 API Key</button></div>
      <div id="keyMsg" class="msg"></div>
      <div class="table-wrap" style="margin-top:14px"><table><thead><tr><th>备注名称</th><th>Key 预览</th><th>角色</th><th id="thKeyOwner" class="hidden">归属账号</th><th>调用次数</th><th>状态</th><th>操作</th></tr></thead><tbody id="keysTbody"></tbody></table></div>
    </div>
  </section>
  <section id="panel-voices" class="hidden">
    <div id="uploadVoiceCard" class="card"><div class="card-title"><span>上传音频炼制音色（先去背景音试听纯干声 → 确认入库）</span><span class="hint">支持拖拽 MP3/WAV/M4A · UVR5 去背景音 + Whisper 识别台词</span></div>
      <form id="uploadVoiceForm">
        <div id="voiceDropZone" class="file-drop" onclick="$('voiceFile').click()"><div id="voiceFileLabel" style="font-weight:600">点击选择或直接拖拽 MP3 / WAV / M4A 音频到这里</div><div class="hint" style="margin-top:4px">建议截取 6 ~ 20 秒清晰人声（单段上限 22 秒）</div><input id="voiceFile" type="file" accept=".mp3,.wav,.m4a,.ogg,.flac,.aac,audio/*" style="display:none" /></div>
        <div id="localAudioWrap" class="hidden" style="margin-bottom:12px"><div class="row" style="justify-content:space-between;margin-bottom:6px"><label>原音频试听与起止区间截取</label><button id="btnPlaySelection" class="btn btn-ghost" type="button" onclick="togglePlaySelection()">试听选中区间</button></div><audio id="localAudioPlayer" controls style="margin-bottom:10px"></audio><div id="dualRangeWrap" class="dual-range-box hidden"><div class="dual-range-head"><span>起始：<strong id="rangeStartLabel" class="mono">0.0s</strong></span><span id="rangeDurLabel" class="badge online">已选 0.0s</span><span>结束：<strong id="rangeEndLabel" class="mono">0.0s</strong></span></div><div class="dual-range"><div class="dual-track"></div><div id="dualRangeFill" class="dual-fill" style="left:0%;width:100%"></div><input id="rangeStart" type="range" min="0" max="20" step="0.1" value="0" /><input id="rangeEnd" type="range" min="0" max="20" step="0.1" value="20" /></div></div></div>
        <div class="row"><div class="field"><label>起始秒（可选）</label><input id="upStartSec" type="number" step="0.1" min="0" placeholder="0" /></div><div class="field"><label>结束秒（可选）</label><input id="upEndSec" type="number" step="0.1" min="0" placeholder="15" /></div></div>
        <div class="row" style="justify-content:space-between;margin-bottom:12px"><label class="chk-row"><input id="upRemoveBgm" type="checkbox" checked /><span>自动去除背景音 / BGM（UVR5 MDX-Net 提取纯干声）</span></label><button id="refineBtn" class="btn" type="submit">① 炼制纯干声并识别台词</button></div>
        <div id="upMsg" class="msg"></div>
      </form>
      <div id="refinePreviewBox" class="step-panel hidden"><div class="step-header"><span>第二步：试听纯干声并确认参考台词后入库</span><span id="refineMetaBadge" class="badge online">纯干声已就绪</span></div><audio id="refinedAudioPlayer" controls style="margin-bottom:12px"></audio>
        <form id="commitVoiceForm"><div class="field"><label>识别出的参考台词（可直接修改纠错）</label><textarea id="upTranscript" required></textarea></div>
          <div class="row"><div class="field"><label>音色 ID（字母/数字/_/-）</label><input id="upVoiceId" type="text" required pattern="[A-Za-z0-9_-]{1,48}" /></div><div class="field"><label>中文展示名（可选）</label><input id="upDisplayName" type="text" placeholder="例如 温柔女声" /></div><div class="field"><label>保存目标</label><select id="upTarget"><option value="public_direct">直接发布到「公共声音库」（免审核）</option><option value="private">保存到「我的私有声音库」</option></select></div></div>
          <div class="row"><button id="commitBtn" class="btn" type="submit">② 确认无误，上传入库</button><button class="btn btn-ghost" type="button" onclick="resetRefineStep()">重新调区间 / 重炼</button></div><div id="commitMsg" class="msg"></div>
        </form>
      </div>
    </div>
    <div id="ttsPreviewCard" class="card hidden"><div class="card-title"><span>Colab 在线实时合成试听</span><span class="hint">可直接选音色试听，或点下方卡片「在线试听」</span></div>
      <div class="grid-2" style="margin-bottom:8px"><div class="field" style="margin-bottom:0"><label>选择试听音色</label><select id="ttsPreviewVoice"></select></div><div class="field" style="margin-bottom:0"><label>语速</label><select id="ttsPreviewSpeed"><option value="0.85">0.85x</option><option value="1.0" selected>1.0x</option><option value="1.1">1.1x</option><option value="1.2">1.2x</option></select></div></div>
      <div class="row" style="margin-bottom:8px"><input id="ttsSampleText" type="text" style="flex:1;min-width:200px" value="你好，这是使用当前音色实时合成的试听效果。" /><button id="ttsPreviewBtn" class="btn" onclick="runSelectedTtsPreview()">立即合成试听</button></div>
      <div id="ttsPreviewMsg" class="msg"></div><div id="ttsPlayerWrap" class="hidden" style="margin-top:8px"><div id="ttsPlayerLabel" class="hint" style="margin-bottom:4px"></div><audio id="ttsPlayer" controls></audio></div>
    </div>
    <div class="card"><div class="card-title"><span id="privateVoicesTitle">我的私有声音库</span><span id="privateVoicesCount" class="hint"></span></div><div id="privateVoiceList"></div></div>
    <div class="card"><div class="card-title"><span>公共声音库（全员可用）</span><div class="row"><input id="pubSearch" type="text" placeholder="搜索音色名或 ID..." style="width:180px;padding:6px 10px;font-size:12px" oninput="renderPublicVoices()" /><span id="publicVoicesCount" class="hint"></span></div></div><div id="publicVoiceList"></div></div>
  </section>
  <section id="panel-pending" class="hidden"><div class="card"><div class="card-title"><span>待审核公共库投稿</span><span class="hint">批准后并入公共库并在 Colab 热重载生效</span></div><div id="pendingVoiceList"></div></div></section>
  <section id="panel-users" class="hidden">
    <div class="card"><div class="card-title"><span>给朋友开通新账号（仅管理员）</span><span class="hint">新账号仅可见个人页</span></div>
      <form id="createUserForm"><div class="row"><div class="field"><label>用户名</label><input id="cuUsername" type="text" required pattern="[A-Za-z0-9_.-]{2,32}" /></div><div class="field"><label>初始密码（≥6位）</label><input id="cuPassword" type="text" required minlength="6" /></div><div class="field"><label>昵称</label><input id="cuDisplay" type="text" /></div><div class="field" style="max-width:110px"><label>Key 上限</label><input id="cuMaxKeys" type="number" min="1" max="50" value="5" /></div></div>
        <div class="row" style="justify-content:space-between"><label class="chk-row"><input id="cuCanUpload" type="checkbox" checked />允许上传音色</label><button class="btn" type="submit">创建用户账号</button></div><div id="userMsg" class="msg"></div></form>
    </div>
    <div class="card"><div class="card-title"><span>已开通账号列表</span><span id="usersCountHint" class="hint"></span></div><div class="table-wrap"><table><thead><tr><th>用户名</th><th>昵称</th><th>角色</th><th>上传音色</th><th>Key/上限</th><th>状态</th><th>操作</th></tr></thead><tbody id="usersTbody"></tbody></table></div></div>
  </section>
</div>
<div id="pwdModal" class="modal-mask hidden"><div class="card modal-card"><div class="card-title"><span>修改登录密码</span><button class="btn btn-ghost" onclick="toggleModal('pwdModal',false)">关闭</button></div><form id="pwdForm"><div class="field"><label>原密码</label><input id="oldPwd" type="password" required /></div><div class="field"><label>新密码（≥6位）</label><input id="newPwd" type="password" minlength="6" required /></div><button class="btn" type="submit" style="width:100%">确认修改</button><div id="pwdMsg" class="msg"></div></form></div></div>
<div id="renameVoiceModal" class="modal-mask hidden"><div class="card modal-card"><div class="card-title"><span>修改音色 ID 与显示名</span><button class="btn btn-ghost" onclick="toggleModal('renameVoiceModal',false)">关闭</button></div><form id="renameVoiceForm"><input id="rnTier" type="hidden" /><input id="rnOldId" type="hidden" /><div class="field"><label>音色 ID</label><input id="rnNewId" type="text" required pattern="[A-Za-z0-9_-]{1,48}" /></div><div class="field"><label>中文显示名</label><input id="rnDisplayName" type="text" maxlength="40" /></div><button id="rnBtn" class="btn" type="submit" style="width:100%">保存修改并热更新</button><div id="rnMsg" class="msg"></div></form></div></div>
<script>
const $=id=>document.getElementById(id),TOKEN_KEY="drama3_portal_session_v2",APP_BASE=location.pathname.replace(/\\/+$/,"");
let TTS_ORIGIN="__TTS_PUBLIC_ORIGIN__";if(!TTS_ORIGIN||TTS_ORIGIN.startsWith("__"))TTS_ORIGIN=location.origin;
let sessionToken=localStorage.getItem(TOKEN_KEY)||"",currentUser=null,isColabOnline=false,offlineStreak=0,cachedVoices={public:[],private:[],pending:[]},localBlobUrl=null,selectedVoiceFile=null,audioTotalDuration=0,currentRefineId="",selectionPlayActive=false,ttsBlobUrl=null,statusTimer=null;
const esc=s=>String(s??"").replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const showMsg=(id,t,err)=>{const e=$(id);e.textContent=t||"";e.className="msg"+(t?(err?" err":" ok"):"");};
const toggleModal=(id,open)=>{$(id).classList.toggle("hidden",!open);if(id==="pwdModal"&&open){showMsg("pwdMsg","");$("oldPwd").value=$("newPwd").value="";}};
const copyText=t=>navigator.clipboard?navigator.clipboard.writeText(t).then(()=>alert("已复制："+t)).catch(()=>prompt("请手动复制：",t)):prompt("请手动复制：",t);
const bindForm=(id,fn)=>$(id).addEventListener("submit",async e=>{e.preventDefault();await fn(e);});
async function apiFetch(path,opts={}){const r=await fetch((path.startsWith("/")?APP_BASE+path:path),{...opts,headers:{...(opts.headers||{}),Authorization:"Bearer "+sessionToken}});if(r.status===401){logout("登录状态已过期，请重新登录");throw new Error("未登录");}return r;}
async function apiJson(path,method="GET",body=null){const opts={method};if(body!==null){opts.headers={"Content-Type":"application/json"};opts.body=JSON.stringify(body);}const r=await apiFetch(path,opts),txt=await r.text();let d={};try{d=JSON.parse(txt);}catch(_){}if(!r.ok)throw new Error(d.detail||txt.slice(0,200)||`HTTP ${r.status}`);return d;}
function switchTab(name){document.querySelectorAll("#navTabs .tab").forEach(b=>b.classList.toggle("active",b.dataset.tab===name));["overview","voices","pending","users"].forEach(id=>$("panel-"+id)?.classList.toggle("hidden",id!==name));}
function applyRoleUI(u){const adm=u.role==="admin";$("headerTitle").textContent=adm?"Drama 3 TTS 管理后台":"Drama 3 TTS 用户中心";$("headerSub").textContent=`当前账号：${u.display_name} (@${u.username})`;$("roleBadge").className="badge "+(adm?"admin":"user");$("roleBadge").textContent=adm?"管理员":"普通用户";["tabBtnPending","tabBtnUsers","adminKeyRoleWrap","thKeyOwner"].forEach(id=>$(id).classList.toggle("hidden",!adm));$("keysCardTitle").textContent=adm?"全站 API Key 管理":"我的专属 API Key（自助创建与管理）";$("privateVoicesTitle").textContent=adm?"全站私有声音库":"我的私有声音库（仅自己可见）";$("uploadVoiceCard").classList.toggle("hidden",!adm&&!u.can_upload_voice);$("epFishBase").textContent="Base URL: "+TTS_ORIGIN;$("epFishTts").textContent="POST "+TTS_ORIGIN+"/v1/tts";$("epOpenaiBase").textContent="Base URL: "+TTS_ORIGIN+"/v1";$("epOpenaiSpeech").textContent="POST "+TTS_ORIGIN+"/v1/audio/speech";}
async function initSession(){if(!sessionToken)return;try{const r=await fetch(APP_BASE+"/portal-api/me",{headers:{Authorization:"Bearer "+sessionToken}});if(!r.ok)return logout();currentUser=(await r.json()).user;$("loginView").classList.add("hidden");$("appView").classList.remove("hidden");applyRoleUI(currentUser);switchTab("overview");await refreshAll();if(statusTimer)clearInterval(statusTimer);statusTimer=setInterval(loadStatus,12000);}catch(_){}}
function logout(tip){if(statusTimer){clearInterval(statusTimer);statusTimer=null;}localStorage.removeItem(TOKEN_KEY);sessionToken="";currentUser=null;$("appView").classList.add("hidden");$("loginView").classList.remove("hidden");$("loginPass").value="";if(tip)showMsg("loginMsg",tip,true);}
async function loadStatus(){if(!sessionToken)return;try{const st=await apiJson("/portal-api/status"),prev=isColabOnline;if(st.online){offlineStreak=0;isColabOnline=true;}else if(isColabOnline&&(++offlineStreak>=2||st.power_state==="stopping"))isColabOnline=false;const b=$("statusBadge");b.className="badge "+(isColabOnline?"online":st.power_state==="starting"?"starting":"offline");b.innerHTML=`<span class="dot"></span>${isColabOnline?"Colab 在线":st.power_state==="starting"?"开机中...":"Colab 未开机"}`;$("statOnline").textContent=isColabOnline?"在线可用":st.power_state==="starting"?"启动中":"已关机";if(st.online){$("statGpu").textContent=st.gpu_name||"NVIDIA GPU";$("statVram").textContent=st.vram_total_mb?`${st.vram_used_mb} / ${st.vram_total_mb} MB`:"-";}else if(!isColabOnline)$("statGpu").textContent=$("statVram").textContent="-";$("statVoiceCount").textContent=`${isColabOnline?(st.online_voices_count||st.public_voices_count||0):(st.public_voices_count||0)} 个`;$("colabMetaHint").textContent=isColabOnline?"当前推理在线，可直接调用或试听":"当前推理未开机，仍可管理 Key 与上传音色";$("ttsPreviewCard").classList.toggle("hidden",!isColabOnline);if(prev!==isColabOnline)renderVoiceLists();}catch(_){}}
async function loadKeys(){const keys=(await apiJson("/portal-api/keys")).keys||[],adm=currentUser.role==="admin";$("keysLimitHint").textContent=adm?`全站共 ${keys.length} 个 API Key`:`已创建 ${keys.length} / ${currentUser.max_keys} 个`;$("keysTbody").innerHTML=keys.length?keys.map(k=>{const kid=esc(k.id),en=k.enabled!==false;return`<tr><td>${esc(k.name)}</td><td class="mono">${esc(k.key_preview||k.id)}</td><td><span class="badge">${esc(k.role||"tts_only")}</span></td>${adm?`<td class="mono">${esc(k.owner_username||"-")}</td>`:""}<td class="mono">${Number(k.request_count||0)}</td><td><span class="badge ${en?'online':'offline'}">${en?'启用':'停用'}</span></td><td class="row"><button class="btn btn-ghost" onclick="actKey('${kid}','PATCH',{enabled:${!en}})">${en?'停用':'启用'}</button><button class="btn btn-danger" onclick="if(confirm('确定永久删除该 API Key？'))actKey('${kid}','DELETE')">删除</button></td></tr>`;}).join(""):`<tr><td colspan="7" class="hint" style="text-align:center;padding:18px">暂无 API Key，请点击上方「生成新 Key」。</td></tr>`;}
async function actKey(kid,m,body=null){try{showMsg("keyMsg","");await apiJson(`/portal-api/keys/${encodeURIComponent(kid)}`,m,body);await loadKeys();}catch(e){showMsg("keyMsg",e.message,true);}}
function voiceCardHtml(v,tier){const vid=esc(v.voice_id),dn=v.display_name||v.voice_id,adm=currentUser?.role==="admin",mine=currentUser&&v.owner_username===currentUser.username,title=v.display_name&&v.display_name!==v.voice_id?`${esc(v.display_name)} <span class="mono hint">(${vid})</span>`:`<span class="mono">${vid}</span>`,src=`${APP_BASE}/portal-api/voices/audio/${tier}/${encodeURIComponent(v.voice_id)}?st=${encodeURIComponent(sessionToken)}&t=${Math.floor(v.updated_at||0)}`;let acts=`<button class="btn btn-ghost" onclick="copyText('${vid}')">复制 ID</button>`;if(isColabOnline&&tier!=="pending")acts+=`<button class="btn btn-ghost" onclick="runTtsPreview('${vid}',this)">在线试听</button>`;if(tier!=="pending"&&(tier==="private"||adm||mine))acts+=`<button class="btn btn-ghost" data-tier="${tier}" data-vid="${vid}" data-dname="${esc(dn)}" onclick="openRenameModal(this)">改名/改ID</button>`;if(tier==="private")acts+=`<button class="btn btn-ok" onclick="submitPrivateToPublic('${vid}')">发布到公共库</button><button class="btn btn-danger" onclick="delVoice('/portal-api/voices/private/${encodeURIComponent(v.voice_id)}','${vid}')">删除</button>`;else if(tier==="pending"&&adm)acts+=`<button class="btn btn-ok" onclick="approvePending('${vid}')">批准入公共库</button><button class="btn btn-danger" onclick="delVoice('/portal-api/admin/pending/${encodeURIComponent(v.voice_id)}','${vid}')">驳回</button>`;else if(tier==="public"&&adm)acts+=`<button class="btn btn-danger" onclick="delVoice('/portal-api/admin/public/${encodeURIComponent(v.voice_id)}','${vid}')">删除</button>`;return`<div class="item-box"><div class="item-head"><div><strong>${title}</strong>${v.owner_username?`<span class="badge" style="margin-left:6px">@${esc(v.owner_username)}</span>`:""} <span class="hint">${Number(v.duration_sec||0).toFixed(1)}s</span></div><div class="row">${acts}</div></div><div class="transcript">${esc(v.transcript||"（无转写台词）")}</div><audio controls preload="none" src="${src}"></audio></div>`;}
function renderPublicVoices(){const q=($("pubSearch").value||"").trim().toLowerCase(),all=cachedVoices.public||[],list=all.filter(v=>!q||v.voice_id.toLowerCase().includes(q)||(v.display_name||"").toLowerCase().includes(q));$("publicVoicesCount").textContent=`${list.length} / ${all.length} 个`;$("publicVoiceList").innerHTML=list.length?list.map(v=>voiceCardHtml(v,"public")).join(""):'<div class="hint">没有匹配的公共音色</div>';}
function renderVoiceLists(){const priv=cachedVoices.private||[],pub=cachedVoices.public||[];$("privateVoicesCount").textContent=`共 ${priv.length} 个`;$("privateVoiceList").innerHTML=priv.length?priv.map(v=>voiceCardHtml(v,"private")).join(""):'<div class="hint">暂无私有音色。</div>';renderPublicVoices();const sel=$("ttsPreviewVoice"),prev=sel.value,opt=v=>`<option value="${esc(v.voice_id)}">${v.display_name&&v.display_name!==v.voice_id?`${esc(v.display_name)} (${esc(v.voice_id)})`:esc(v.voice_id)}</option>`;sel.innerHTML=(priv.length?`<optgroup label="私有库 (${priv.length})">${priv.map(opt).join("")}</optgroup>`:"")+(pub.length?`<optgroup label="公共库 (${pub.length})">${pub.map(opt).join("")}</optgroup>`:"")||'<option value="">暂无音色</option>';if(prev&&[...sel.options].some(o=>o.value===prev))sel.value=prev;if(currentUser?.role==="admin"){const pend=cachedVoices.pending||[];$("pendingCountTag").textContent=pend.length?`(${pend.length})`:"";$("pendingVoiceList").innerHTML=pend.length?pend.map(v=>voiceCardHtml(v,"pending")).join(""):'<div class="hint">当前没有待审核投稿。</div>';}}
async function loadVoices(){cachedVoices=await apiJson("/portal-api/voices");renderVoiceLists();}
async function delVoice(url,vid){if(!confirm(`确定删除音色「${vid}」吗？`))return;try{await apiJson(url,"DELETE");await loadVoices();}catch(e){alert("操作失败："+e.message);}}
async function approvePending(vid){try{await apiJson(`/portal-api/admin/pending/${encodeURIComponent(vid)}/approve`,"POST");await refreshAll();}catch(e){alert("批准失败："+e.message);}}
async function submitPrivateToPublic(vid){const dn=prompt(`将私有音色「${vid}」发布到公共库，中文展示名（留空沿用原名）：`,"");if(dn===null)return;try{await apiJson(`/portal-api/voices/private/${encodeURIComponent(vid)}/submit-public`,"POST",{display_name:dn.trim()});alert("已直接发布到公共声音库并热更新生效！");await loadVoices();}catch(e){alert("发布失败："+e.message);}}
function openRenameModal(btn){showMsg("rnMsg","");$("rnTier").value=btn.dataset.tier;$("rnOldId").value=$("rnNewId").value=btn.dataset.vid;$("rnDisplayName").value=btn.dataset.dname||"";toggleModal("renameVoiceModal",true);}
async function runSelectedTtsPreview(){const v=$("ttsPreviewVoice").value;if(!v)return showMsg("ttsPreviewMsg","请先选择音色",true);await runTtsPreview(v,$("ttsPreviewBtn"));}
async function runTtsPreview(vid,btn){showMsg("ttsPreviewMsg","");const text=($("ttsSampleText").value||"").trim();if(!text)return showMsg("ttsPreviewMsg","请输入试听文本",true);const speed=parseFloat($("ttsPreviewSpeed").value||"1.0");if([...$("ttsPreviewVoice").options].some(o=>o.value===vid))$("ttsPreviewVoice").value=vid;const targets=[btn,$("ttsPreviewBtn")].filter((e,i,a)=>e&&a.indexOf(e)===i),saved=targets.map(e=>e.textContent);targets.forEach(e=>{e.disabled=true;e.textContent="合成中...";});showMsg("ttsPreviewMsg",`正在使用「${vid}」实时合成...`);try{const t0=performance.now(),r=await apiFetch("/portal-api/tts-preview",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({voice_id:vid,text,speed})});if(!r.ok)throw new Error((await r.text()).slice(0,200));const blob=await r.blob(),sec=((performance.now()-t0)/1000).toFixed(1);if(ttsBlobUrl)URL.revokeObjectURL(ttsBlobUrl);ttsBlobUrl=URL.createObjectURL(blob);$("ttsPlayerLabel").textContent=`实时合成音色：${vid}（语速 ${speed}x，耗时 ${sec}s）`;$("ttsPlayerWrap").classList.remove("hidden");$("ttsPlayer").src=ttsBlobUrl;$("ttsPlayer").play().catch(()=>{});showMsg("ttsPreviewMsg",`合成完成（${sec}s）`);}catch(e){showMsg("ttsPreviewMsg","在线试听失败："+e.message,true);}finally{targets.forEach((e,i)=>{e.disabled=false;e.textContent=saved[i];});}}
async function loadUsers(){if(currentUser?.role!=="admin")return;const users=(await apiJson("/portal-api/admin/users")).users||[];$("usersCountHint").textContent=`共 ${users.length} 个账号`;$("usersTbody").innerHTML=users.map(u=>{const un=esc(u.username),adm=u.role==="admin";return`<tr><td class="mono">${un}</td><td>${esc(u.display_name)}</td><td><span class="badge ${adm?'admin':'user'}">${adm?'管理员':'普通用户'}</span></td><td>${u.can_upload_voice?'允许':'禁止'}</td><td>${(u.key_ids||[]).length}/${u.max_keys}</td><td><span class="badge ${u.enabled?'online':'offline'}">${u.enabled?'正常':'禁用'}</span></td><td class="row"><button class="btn btn-ghost" onclick="resetUserPwd('${un}')">重置密码</button>${adm?'':`<button class="btn btn-ghost" onclick="actUser('${un}','PATCH',{enabled:${!u.enabled}})">${u.enabled?'禁用':'启用'}</button><button class="btn btn-danger" onclick="if(confirm('删除用户并吊销其所有 Key？'))actUser('${un}','DELETE')">删除</button>`}</td></tr>`;}).join("");}
async function actUser(un,m,body=null){try{await apiJson(`/portal-api/admin/users/${encodeURIComponent(un)}`,m,body);await refreshAll();}catch(e){alert("操作失败："+e.message);}}
async function resetUserPwd(un){const np=prompt(`为用户「${un}」输入新密码（≥6位）：`);if(np)await actUser(un,"PATCH",{new_password:np});}
async function refreshAll(){await Promise.all([loadStatus(),loadKeys(),loadVoices(),loadUsers()]);}
function updateDualRangeVisuals(src){const rs=$("rangeStart"),re=$("rangeEnd"),iS=$("upStartSec"),iE=$("upEndSec"),maxD=Math.max(2,audioTotalDuration||20),gap=Math.min(1.5,maxD*.5);let s=parseFloat(src==="num"?iS.value:rs.value),e=parseFloat(src==="num"?iE.value:re.value);s=Math.max(0,Math.min(maxD,Number.isFinite(s)?s:0));e=Math.max(0,Math.min(maxD,Number.isFinite(e)?e:Math.min(maxD,18)));if(src==="start"&&s>e-gap)s=Math.max(0,e-gap);else if(e<s+gap)e=Math.min(maxD,s+gap);s=Math.round(s*10)/10;e=Math.round(e*10)/10;rs.value=s.toFixed(1);re.value=e.toFixed(1);if(src!=="num"||iS.value!=="")iS.value=s.toFixed(1);if(src!=="num"||iE.value!=="")iE.value=e.toFixed(1);$("dualRangeFill").style.left=(s/maxD*100).toFixed(2)+"%";$("dualRangeFill").style.width=Math.max(0,(e-s)/maxD*100).toFixed(2)+"%";$("rangeStartLabel").textContent=s.toFixed(1)+"s";$("rangeEndLabel").textContent=e.toFixed(1)+"s";const span=Math.max(0,e-s);$("rangeDurLabel").className="badge "+(span>22?"starting":"online");$("rangeDurLabel").textContent=span>22?`已选 ${span.toFixed(1)}s（将自动截前 22s）`:`已选 ${span.toFixed(1)}s / 总长 ${maxD.toFixed(1)}s`;}
function togglePlaySelection(){const p=$("localAudioPlayer"),b=$("btnPlaySelection");if(!p.src)return;if(selectionPlayActive&&!p.paused){p.pause();selectionPlayActive=false;b.textContent="试听选中区间";return;}p.currentTime=Math.max(0,parseFloat($("upStartSec").value||"0")||0);selectionPlayActive=true;b.textContent="停止选区试听";p.play().catch(()=>{selectionPlayActive=false;b.textContent="试听选中区间";});}
function resetRefineStep(){currentRefineId="";$("refinePreviewBox").classList.add("hidden");showMsg("commitMsg","");const rp=$("refinedAudioPlayer");rp.pause();rp.removeAttribute("src");rp.load();}
function handleVoiceFile(f){if(!f)return;selectedVoiceFile=f;resetRefineStep();showMsg("upMsg","");$("voiceFileLabel").textContent=`已选择：${f.name} (${(f.size/1024).toFixed(0)} KB)`;if(localBlobUrl)URL.revokeObjectURL(localBlobUrl);localBlobUrl=URL.createObjectURL(f);$("localAudioPlayer").src=localBlobUrl;$("localAudioWrap").classList.remove("hidden");if(!$("upVoiceId").value.trim())$("upVoiceId").value=f.name.replace(/\\.[^.]+$/,"").replace(/[^A-Za-z0-9_-]+/g,"_").replace(/^_+|_+$/g,"").slice(0,32).toLowerCase();}
$("localAudioPlayer").addEventListener("loadedmetadata",ev=>{const d=Number(ev.target.duration||0);if(!Number.isFinite(d)||d<=0)return;audioTotalDuration=Math.round(d*10)/10;const ie=Math.min(audioTotalDuration,18);$("rangeStart").max=$("rangeEnd").max=audioTotalDuration.toFixed(1);$("rangeStart").value=$("upStartSec").value="0.0";$("rangeEnd").value=$("upEndSec").value=ie.toFixed(1);$("dualRangeWrap").classList.remove("hidden");updateDualRangeVisuals("init");});
$("localAudioPlayer").addEventListener("timeupdate",ev=>{const en=parseFloat($("upEndSec").value||"");if(selectionPlayActive&&Number.isFinite(en)&&ev.target.currentTime>=en){ev.target.pause();selectionPlayActive=false;$("btnPlaySelection").textContent="试听选中区间";}});
[["rangeStart","start"],["rangeEnd","end"],["upStartSec","num"],["upEndSec","num"]].forEach(([id,t])=>$(id).addEventListener("input",()=>updateDualRangeVisuals(t)));
$("voiceFile").addEventListener("change",ev=>handleVoiceFile(ev.target.files?.[0]));
["dragenter","dragover","dragleave","drop"].forEach(ev=>$("voiceDropZone").addEventListener(ev,e=>{e.preventDefault();e.stopPropagation();$("voiceDropZone").classList.toggle("dragover",ev==="dragenter"||ev==="dragover");if(ev==="drop")handleVoiceFile(e.dataTransfer?.files?.[0]);}));
bindForm("loginForm",async()=>{showMsg("loginMsg","");$("loginBtn").disabled=true;try{const r=await fetch(APP_BASE+"/portal-api/login",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({username:$("loginUser").value.trim(),password:$("loginPass").value})}),d=await r.json().catch(()=>({}));if(!r.ok)return showMsg("loginMsg",d.detail||"账号或密码错误",true);sessionToken=d.token;localStorage.setItem(TOKEN_KEY,sessionToken);await initSession();}catch(err){showMsg("loginMsg","网络异常："+err.message,true);}finally{$("loginBtn").disabled=false;}});
bindForm("createKeyForm",async()=>{showMsg("keyMsg","");$("newKeyReveal").classList.add("hidden");$("createKeyBtn").disabled=true;try{const body={name:$("newKeyName").value.trim()};if(currentUser.role==="admin")body.role=$("newKeyRole").value;const d=await apiJson("/portal-api/keys","POST",body);$("newKeyPlain").textContent=d.key.key;$("newKeyReveal").classList.remove("hidden");$("newKeyName").value="";await loadKeys();}catch(err){showMsg("keyMsg",err.message,true);}finally{$("createKeyBtn").disabled=false;}});
bindForm("uploadVoiceForm",async()=>{showMsg("upMsg","");showMsg("commitMsg","");const f=selectedVoiceFile||$("voiceFile").files?.[0];if(!f)return showMsg("upMsg","请先选择或拖拽音频文件",true);const bgm=$("upRemoveBgm").checked,btn=$("refineBtn");btn.disabled=true;btn.textContent=bgm?"正在去除背景音并识别台词...":"正在裁剪提纯...";try{const fd=new FormData();fd.append("file",f,f.name);const qs=new URLSearchParams({remove_bgm:bgm?"true":"false"});if($("upStartSec").value.trim())qs.set("start_sec",$("upStartSec").value.trim());if($("upEndSec").value.trim())qs.set("end_sec",$("upEndSec").value.trim());const r=await apiFetch("/portal-api/voices/refine?"+qs.toString(),{method:"POST",body:fd}),txt=await r.text();let d={};try{d=JSON.parse(txt);}catch(_){}if(!r.ok)throw new Error(d.detail||txt.slice(0,220));currentRefineId=d.refine_id||"";const tag=d.vocal_separated?"UVR5 纯干声（已去背景音）":"原音提纯";$("refineMetaBadge").textContent=`${tag} · ${Number(d.duration_sec||0).toFixed(1)}s`;$("upTranscript").value=d.transcript||"";$("refinedAudioPlayer").src=`${APP_BASE}/portal-api/voices/refine/${encodeURIComponent(currentRefineId)}/audio?st=${encodeURIComponent(sessionToken)}&t=${Date.now()}`;$("refinePreviewBox").classList.remove("hidden");showMsg("upMsg",`第一步炼制完成（${tag}），请试听确认后入库。`);}catch(err){showMsg("upMsg","炼制失败："+err.message,true);}finally{btn.disabled=false;btn.textContent="① 炼制纯干声并识别台词";}});
bindForm("commitVoiceForm",async()=>{showMsg("commitMsg","");if(!currentRefineId)return showMsg("commitMsg","请先完成第一步炼制",true);const btn=$("commitBtn");btn.disabled=true;btn.textContent="正在写入声音库...";try{const d=await apiJson("/portal-api/voices/commit","POST",{refine_id:currentRefineId,voice_id:$("upVoiceId").value.trim(),display_name:$("upDisplayName").value.trim(),target:$("upTarget").value,transcript:$("upTranscript").value.trim()});showMsg("upMsg",d.message||"音色已入库");resetRefineStep();$("upVoiceId").value=$("upDisplayName").value="";await loadVoices();}catch(err){showMsg("commitMsg",err.message,true);}finally{btn.disabled=false;btn.textContent="② 确认无误，上传入库";}});
bindForm("createUserForm",async()=>{showMsg("userMsg","");try{await apiJson("/portal-api/admin/users","POST",{username:$("cuUsername").value.trim(),password:$("cuPassword").value,display_name:$("cuDisplay").value.trim(),max_keys:parseInt($("cuMaxKeys").value||"5",10),can_upload_voice:$("cuCanUpload").checked});$("cuUsername").value=$("cuPassword").value=$("cuDisplay").value="";showMsg("userMsg","新用户账号已创建");await loadUsers();}catch(err){showMsg("userMsg",err.message,true);}});
bindForm("pwdForm",async()=>{showMsg("pwdMsg","");try{const d=await apiJson("/portal-api/change-password","POST",{old_password:$("oldPwd").value,new_password:$("newPwd").value});if(d.token){sessionToken=d.token;localStorage.setItem(TOKEN_KEY,sessionToken);}showMsg("pwdMsg","密码已更新");setTimeout(()=>toggleModal("pwdModal",false),700);}catch(err){showMsg("pwdMsg",err.message,true);}});
bindForm("renameVoiceForm",async()=>{showMsg("rnMsg","");$("rnBtn").disabled=true;try{const d=await apiJson(`/portal-api/voices/${encodeURIComponent($("rnTier").value)}/${encodeURIComponent($("rnOldId").value)}`,"PATCH",{new_voice_id:$("rnNewId").value.trim(),display_name:$("rnDisplayName").value.trim()});showMsg("rnMsg",d.message||"已更新");await loadVoices();setTimeout(()=>toggleModal("renameVoiceModal",false),500);}catch(err){showMsg("rnMsg",err.message,true);}finally{$("rnBtn").disabled=false;}});
initSession();
</script></body></html>"""


def _read_json(path: Path) -> dict[str, Any]:
    with suppress(Exception):
        if path.is_file() and isinstance(data := json.loads(path.read_text(encoding="utf-8")), dict):
            return data
    return {}


def _write_json(path: Path, data: Any, *, mode: int | None = None) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    if mode is not None:
        with suppress(OSError):
            os.chmod(path, mode)


def _wav_duration(path: Path) -> float:
    with suppress(Exception):
        with wave.open(str(path), "rb") as wf:
            return round(wf.getnframes() / float(wf.getframerate() or 44100), 2)
    return 0.0


def _mask_key(raw: str) -> str:
    s = (raw or "").strip()
    return f"{s[:10]}...{s[-4:]}" if len(s) > 16 else (f"{s[:4]}****" if len(s) > 4 else "****")


def _valid_vid(voice_id: str, label: str = "音色 ID") -> str:
    vid = (voice_id or "").strip()
    if not _VOICE_ID_RE.fullmatch(vid):
        raise HTTPException(status_code=400, detail=f"{label} 仅支持 1~48 位字母、数字、下划线或连字符")
    return vid


def create_tts_studio_app(colab_ctrl: ColabController, user_store: StudioUserStore | None = None) -> FastAPI:
    """构建带账号分权隔离的独立 Drama 3 TTS 门户与推理网关。"""
    studio = FastAPI(title="Drama 3 TTS Portal", docs_url=None, redoc_url=None, openapi_url=None)
    store = user_store or StudioUserStore(Path(os.environ.get("NOVELAGY_STUDIO_USERS_FILE") or (colab_ctrl.config_path.parent / ".studio_users.json")))
    admin_user, init_pwd = store.ensure_admin(os.environ.get("NOVELAGY_ADMIN_USER", "admin"), os.environ.get("NOVELAGY_ADMIN_PASS") or None)
    if init_pwd:
        print(f"[NovelAGY] 门户初始管理员账号: {admin_user['username']} / 密码: {init_pwd}")

    def _ad() -> Path:
        return colab_ctrl._assets_dir()

    def _http() -> httpx.AsyncClient:
        return colab_ctrl.get_http_client() if hasattr(colab_ctrl, "get_http_client") else httpx.AsyncClient(timeout=30.0)

    def _admin_key() -> str:
        return (colab_ctrl.tts_api_key or "").strip()

    def _sync_secret() -> str:
        return (os.environ.get("NOVELAGY_KEYS_SYNC_SECRET") or "").strip() or str(_read_json(_ad() / "drama3_config.json").get("vps_keys_sync_secret") or "").strip()

    def _public_origin() -> str:
        if dom := (os.environ.get("NOVELAGY_TTS_PUBLIC_DOMAIN") or "").strip().rstrip("/"):
            return dom
        cd = str(_read_json(_ad() / "drama3_config.json").get("custom_domain") or "").strip().rstrip("/")
        return (cd if cd.startswith(("http://", "https://")) else f"https://{cd}") if cd else "https://tts.nailong.win"

    async def get_current_user(request: Request, st: str | None = Query(default=None)) -> dict[str, Any]:
        auth = request.headers.get("authorization") or ""
        tok = auth[7:].strip() if auth.lower().startswith("bearer ") else (st or "").strip()
        if not (user := store.verify_session_token(tok)):
            raise HTTPException(status_code=401, detail="请先登录")
        return user

    async def require_admin(user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        if user.get("role") != "admin":
            raise HTTPException(status_code=403, detail="仅管理员可执行此操作")
        return user

    def _require_owner(user: dict[str, Any], owner: str, detail: str) -> None:
        if user["role"] != "admin" and owner != user["username"]:
            raise HTTPException(status_code=403, detail=detail)

    def _ensure_upload(user: dict[str, Any]) -> None:
        if user["role"] != "admin" and not user.get("can_upload_voice", True):
            raise HTTPException(status_code=403, detail="当前账号未开通上传音色权限")

    async def _read_audio_upload(file: UploadFile) -> bytes:
        raw = await file.read()
        if not raw:
            raise HTTPException(status_code=400, detail="上传的音频为空")
        if len(raw) > 80 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="单个音频文件不能超过 80MB")
        return raw

    def _load_keys() -> list[dict[str, Any]]:
        raw = None
        with suppress(Exception):
            p = _ad() / "api_keys.json"
            if p.is_file():
                raw = json.loads(p.read_text(encoding="utf-8"))
        items = raw if isinstance(raw, list) else (raw.get("keys") if isinstance(raw, dict) else [])
        return [x for x in (items or []) if isinstance(x, dict)]

    def _save_keys(items: list[dict[str, Any]]) -> None:
        _write_json(_ad() / "api_keys.json", {"version": 1, "keys": items}, mode=0o600)

    def _sync_keys_payload(items: list[dict[str, Any]]) -> list[dict[str, Any]]:
        return [
            {"id": str(it["id"]).strip(), "name": str(it.get("name") or it["id"]).strip()[:60], "key": str(it["key"]).strip(),
             "role": it.get("role") if it.get("role") in ("tts_only", "voice_upload") else "tts_only", "enabled": bool(it.get("enabled", True))}
            for it in items if str(it.get("id") or "").strip() and str(it.get("key") or "").strip()
        ]

    async def _push_keys(items: list[dict[str, Any]], *, allow_empty: bool = False) -> bool:
        if not colab_ctrl.tts_base_url:
            return False
        hdrs = {"Content-Type": "application/json", **({"Authorization": f"Bearer {_admin_key()}"} if _admin_key() else {}), **({"X-Sync-Secret": _sync_secret()} if _sync_secret() else {})}
        for att in range(2):
            try:
                return (await _http().post(f"{colab_ctrl.tts_base_url}/v1/admin/keys/sync", headers=hdrs, json={"keys": _sync_keys_payload(items), "allow_empty": allow_empty}, timeout=5.0)).status_code == 200
            except Exception:
                if att == 0:
                    await asyncio.sleep(0.3)
        return False

    async def _upstream_admin(method: str, path: str, body: dict[str, Any] | None = None, timeout: float = 30.0) -> httpx.Response | None:
        if not colab_ctrl.tts_base_url or not (ak := _admin_key()):
            return None
        with suppress(Exception):
            return await _http().request(method, f"{colab_ctrl.tts_base_url}/{path.lstrip('/')}", headers={"Authorization": f"Bearer {ak}"}, json=body, timeout=timeout)
        return None

    def _scan_tier(tier: str, filter_owner: str | None = None) -> list[dict[str, Any]]:
        ad, out = _ad(), []
        if tier == "public":
            mraw = _read_json(ad / "voices_meta.json")
            vmeta = mraw.get("voices") if isinstance(mraw.get("voices"), dict) else mraw
            found: dict[str, Path] = {}
            for folder in (ad / "drama3_fast", ad / "public_hub", ad):
                if folder.is_dir():
                    for fp in sorted(folder.glob("*.wav")):
                        found.setdefault(fp.stem, fp)
            for vid, fp in sorted(found.items()):
                tp = next((p for p in (fp.with_name(f"{vid}_transcript.txt"), fp.with_name(f"{vid}.txt")) if p.is_file()), None)
                me = (vmeta.get(vid) or vmeta.get(vid.split("_")[0])) if isinstance(vmeta, dict) else None
                dname = str(me.get("title") or me.get("name") or me.get("display_name") or vid) if isinstance(me, dict) else (me.strip() if isinstance(me, str) and me.strip() else vid)
                st = fp.stat()
                out.append({"voice_id": vid, "display_name": dname, "owner_username": str(me.get("owner_username") or "") if isinstance(me, dict) else "",
                            "transcript": tp.read_text(encoding="utf-8", errors="replace").strip() if tp else "", "duration_sec": _wav_duration(fp), "size_bytes": st.st_size, "updated_at": st.st_mtime})
            return out

        folder = ad / ("private_voices" if tier == "private" else "pending_voices")
        if not folder.is_dir():
            return []
        priv_meta = _read_json(folder / "private_meta.json") if tier == "private" else {}
        for fp in sorted(folder.glob("*.wav")):
            vid = fp.stem
            m = (priv_meta.get(vid) if isinstance(priv_meta.get(vid), dict) else {}) if tier == "private" else _read_json(folder / f"{vid}_submission.json")
            owner = str(m.get("owner_username") or m.get("owner_name") or m.get("submitted_by") or "")
            if filter_owner is not None and owner != filter_owner:
                continue
            tp, st = folder / f"{vid}_transcript.txt", fp.stat()
            out.append({"voice_id": vid, "display_name": str(m.get("display_name") or vid), "owner_username": owner,
                        "transcript": tp.read_text(encoding="utf-8", errors="replace").strip() if tp.is_file() else "", "duration_sec": _wav_duration(fp), "size_bytes": st.st_size, "updated_at": st.st_mtime})
        return sorted(out, key=lambda x: x["updated_at"], reverse=True)

    def _refine_root() -> Path:
        root, now = _ad() / ".refine_cache", time.time()
        root.mkdir(parents=True, exist_ok=True)
        for item in list(root.iterdir()):
            with suppress(Exception):
                if item.is_dir() and now - item.stat().st_mtime > 3600:
                    shutil.rmtree(item, ignore_errors=True)
        return root

    def _load_refine_item(refine_id: str, user: dict[str, Any]) -> tuple[Path, dict[str, Any], Path]:
        if not _REFINE_ID_RE.fullmatch(refine_id.strip()):
            raise HTTPException(status_code=400, detail="非法的预览 ID")
        rdir = _refine_root() / refine_id.strip()
        meta, wav_path = _read_json(rdir / "meta.json"), rdir / "refined.wav"
        if not meta or not wav_path.is_file():
            raise HTTPException(status_code=404, detail="干声试听预览已过期，请重新炼制")
        _require_owner(user, str(meta.get("owner_username") or ""), "无权访问他人的干声预览")
        return rdir, meta, wav_path

    def _run_prepare_wav(raw: bytes, filename: str, out_wav: Path, start_sec: float | None, end_sec: float | None, remove_bgm: bool) -> tuple[float, bool]:
        d = getattr(colab_ctrl, "__dict__", {})
        if "_prepare_reference_wav" in d and "_prepare_reference_wav_ex" not in d:
            return float(colab_ctrl._prepare_reference_wav(raw, filename, out_wav, start_sec, end_sec)), False
        return colab_ctrl._prepare_reference_wav_ex(raw, filename, out_wav, start_sec=start_sec, end_sec=end_sec, remove_bgm=remove_bgm)

    async def _commit_wav(src_wav: Path, vid: str, dname: str, target: str, tr: str, dur: float, user: dict[str, Any]) -> dict[str, Any]:
        adm, ad = user["role"] == "admin", _ad()
        pub_map = {v["voice_id"]: v for v in _scan_tier("public")}
        if target == "private" and vid in pub_map:
            raise HTTPException(status_code=409, detail=f"音色 ID「{vid}」与公共库重名，请换一个 ID")
        if target == "public_direct" and vid in pub_map and not adm and str(pub_map[vid].get("owner_username") or "") != user["username"]:
            raise HTTPException(status_code=409, detail=f"公共音色 ID「{vid}」已存在，请换一个新的 ID")

        dest_dir = ad / ("private_voices" if target == "private" else "drama3_fast")
        dest_dir.mkdir(parents=True, exist_ok=True)
        if target == "private":
            meta = _read_json(dest_dir / "private_meta.json")
            if isinstance(meta.get(vid), dict) and meta[vid].get("owner_username") not in ("", None):
                _require_owner(user, str(meta[vid]["owner_username"]), f"私有音色 ID「{vid}」已被其他用户占用")

        wav_path, txt_path = dest_dir / f"{vid}.wav", dest_dir / f"{vid}_transcript.txt"
        if src_wav.resolve() != wav_path.resolve():
            shutil.copy2(src_wav, wav_path)
        txt_path.write_text(tr + "\n", encoding="utf-8")

        if target == "private":
            meta_p, meta = dest_dir / "private_meta.json", _read_json(dest_dir / "private_meta.json")
            meta[vid] = {"voice_id": vid, "display_name": dname, "owner_username": user["username"], "updated_at": time.time()}
            _write_json(meta_p, meta)
            store.bind_private_voice(user["username"], vid)
            r_up = await _upstream_admin("POST", "/v1/voices/private", {"voice_id": vid, "display_name": dname, "transcript": tr, "audio_base64": base64.b64encode(wav_path.read_bytes()).decode("ascii"), "filename": f"{vid}.wav"}, timeout=120.0)
            hot = bool(r_up and r_up.status_code in (200, 201)) or await colab_ctrl._hot_sync_voice_to_colab(vid, wav_path, txt_path, delete=False, subdir="private_voices", sync_meta=False)
            msg = f"私有音色「{dname} ({vid})」入库成功（{dur:.1f}s）" + ("，已热加载立即可用！" if hot else "，已保存！")
        else:
            meta_p, meta = ad / "voices_meta.json", _read_json(ad / "voices_meta.json")
            (meta["voices"] if isinstance(meta.get("voices"), dict) else meta)[vid] = {"title": dname, "name": dname, "languages": ["zh"], "owner_username": user["username"]}
            _write_json(meta_p, meta)
            hot = await colab_ctrl._hot_sync_voice_to_colab(vid, wav_path, txt_path, delete=False, subdir="drama3_fast", sync_meta=True)
            msg = f"公共音色「{dname} ({vid})」发布成功（{dur:.1f}s）" + ("，免审核已热加载全员可用！" if hot else "，已入公共库，下次开机自动加载！")
        return {"ok": True, "voice_id": vid, "display_name": dname, "transcript": tr, "hot_reloaded": hot, "message": msg}

    # ---------- 内部同步、门户首页与认证 ----------

    @studio.get("/internal/drama3-keys")
    async def internal_drama3_keys(request: Request) -> dict[str, Any]:
        exp, prov = _sync_secret(), (request.headers.get("x-sync-secret") or "").strip()
        if not exp or not prov or not hmac.compare_digest(prov, exp):
            raise HTTPException(status_code=401, detail="Invalid sync secret")
        return {"keys": _sync_keys_payload(_load_keys())}

    @studio.get("/internal-bundle/{token}/{part_idx}")
    async def download_bundle_part(token: str, part_idx: int) -> Response:
        data = colab_ctrl.get_one_time_bundle_part(token, part_idx) if hasattr(colab_ctrl, "get_one_time_bundle_part") else None
        if data is None:
            raise HTTPException(status_code=404, detail="Not Found")
        return Response(content=data, media_type="application/octet-stream")

    @studio.get("/", response_class=HTMLResponse)
    async def portal_home() -> HTMLResponse:
        return HTMLResponse(PORTAL_HTML.replace("__TTS_PUBLIC_ORIGIN__", _public_origin()), headers={"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer"})

    @studio.post("/portal-api/login")
    async def portal_login(req: LoginReq) -> dict[str, Any]:
        if not (user := store.authenticate(req.username, req.password)):
            raise HTTPException(status_code=401, detail="账号或密码错误")
        return {"ok": True, "token": store.issue_session_token(user["username"]), "user": user}

    @studio.get("/portal-api/me")
    async def portal_me(user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        return {"ok": True, "user": user}

    @studio.post("/portal-api/change-password")
    async def portal_change_password(req: ChangePasswordReq, user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        if not store.authenticate(user["username"], req.old_password):
            raise HTTPException(status_code=400, detail="原密码不正确")
        try:
            updated = store.set_password(user["username"], req.new_password)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {"ok": True, "token": store.issue_session_token(updated["username"]), "user": updated}

    @studio.get("/portal-api/status")
    async def portal_status(_u: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        st = await colab_ctrl.get_status()
        return {
            "online": bool(st.get("online")), "power_state": st.get("power_state", "idle"), "gpu_name": st.get("gpu_name", ""),
            "vram_used_mb": st.get("vram_used_mb", 0), "vram_total_mb": st.get("vram_total_mb", 0), "uptime_sec": st.get("uptime_sec", 0.0),
            "online_voices_count": len(st.get("voices") or []), "public_voices_count": len(_scan_tier("public")),
        }

    # ---------- 用户与 API Key 管理 ----------

    @studio.get("/portal-api/admin/users")
    async def portal_list_users(_a: dict[str, Any] = Depends(require_admin)) -> dict[str, Any]:
        return {"users": store.list_users()}

    @studio.post("/portal-api/admin/users")
    async def portal_create_user(req: CreateUserReq, _a: dict[str, Any] = Depends(require_admin)) -> dict[str, Any]:
        try:
            return {"ok": True, "user": store.create_user(username=req.username, password=req.password, display_name=req.display_name, role="user", can_upload_voice=req.can_upload_voice, max_keys=req.max_keys)}
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @studio.patch("/portal-api/admin/users/{username}")
    async def portal_update_user(username: str, req: UpdateUserReq, _a: dict[str, Any] = Depends(require_admin)) -> dict[str, Any]:
        try:
            return {"ok": True, "user": store.update_user(username, display_name=req.display_name, enabled=req.enabled, can_upload_voice=req.can_upload_voice, max_keys=req.max_keys, new_password=req.new_password)}
        except KeyError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @studio.delete("/portal-api/admin/users/{username}")
    async def portal_delete_user(username: str, _a: dict[str, Any] = Depends(require_admin)) -> dict[str, Any]:
        try:
            removed = store.delete_user(username)
        except KeyError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        items, rem_ids = _load_keys(), set(removed.get("key_ids") or [])
        new_items = [it for it in items if it.get("id") not in rem_ids]
        if len(new_items) != len(items):
            _save_keys(new_items)
            await _push_keys(new_items, allow_empty=(not new_items))
        return {"ok": True, "deleted": removed["username"]}

    @studio.get("/portal-api/keys")
    async def portal_list_keys(user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        resp = await _upstream_admin("GET", "/v1/admin/keys", timeout=3.5)
        raw_stats = (resp.json().get("keys") or []) if resp and resp.status_code == 200 else []
        stats = {str(rk["id"]): rk for rk in raw_stats if isinstance(rk, dict) and rk.get("id")}
        all_keys = [
            {"id": (kid := str(it.get("id") or "")), "name": str(it.get("name") or ""), "role": str(it.get("role") or "tts_only"),
             "enabled": bool(it.get("enabled", True)), "key_preview": _mask_key(str(it.get("key") or it.get("key_preview") or "")),
             "created_at": it.get("created_at", 0), "request_count": int((stats.get(kid) or {}).get("request_count") or it.get("request_count") or 0),
             "last_used_at": (stats.get(kid) or {}).get("last_used_at") or it.get("last_used_at")}
            for it in _load_keys()
        ]
        if user["role"] == "admin":
            return {"keys": [{**k, "owner_username": store.find_key_owner(k["id"]) or "admin"} for k in all_keys]}
        owned = set(user.get("key_ids") or [])
        return {"keys": [k for k in all_keys if k["id"] in owned]}

    @studio.post("/portal-api/keys")
    async def portal_create_key(req: CreateKeyReq, user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        if not (name := (req.name or "").strip()[:48]):
            raise HTTPException(status_code=400, detail="请填写 Key 备注名称")
        adm, owner = user["role"] == "admin", user["username"]
        if adm and req.owner_username:
            if not store.get_user(req.owner_username):
                raise HTTPException(status_code=404, detail="指定的归属用户不存在")
            owner = req.owner_username.strip().lower()
        if not adm and len(user.get("key_ids") or []) >= int(user.get("max_keys") or 5):
            raise HTTPException(status_code=400, detail=f"已达到个人 Key 数量上限（{user['max_keys']} 个）")
        role = (req.role if req.role in ("tts_only", "voice_upload") else "tts_only") if adm else "tts_only"
        kid, sval = "k_" + secrets.token_hex(4), "sk-d3-" + secrets.token_urlsafe(24)
        rec = {"id": kid, "name": name if adm else f"@{user['username']} · {name}", "role": role, "key": sval, "enabled": True, "created_at": time.time(), "request_count": 0, "last_used_at": None}
        items = _load_keys() + [rec]
        _save_keys(items)
        await _push_keys(items)
        store.bind_key_id(owner, kid)
        return {"ok": True, "key": {**rec, "key_preview": _mask_key(sval)}}

    @studio.patch("/portal-api/keys/{key_id}")
    async def portal_update_key(key_id: str, req: UpdateKeyReq, user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        if user["role"] != "admin" and key_id not in (user.get("key_ids") or []):
            raise HTTPException(status_code=403, detail="无权操作他人的 API Key")
        items = _load_keys()
        for it in items:
            if it.get("id") == key_id:
                if req.name is not None:
                    it["name"] = req.name.strip()[:48]
                if req.enabled is not None:
                    it["enabled"] = bool(req.enabled)
                _save_keys(items)
                await _push_keys(items)
                return {"ok": True}
        raise HTTPException(status_code=404, detail="未找到该 API Key")

    @studio.delete("/portal-api/keys/{key_id}")
    async def portal_delete_key(key_id: str, user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        if user["role"] != "admin" and key_id not in (user.get("key_ids") or []):
            raise HTTPException(status_code=403, detail="无权删除他人的 API Key")
        items = _load_keys()
        new_items = [it for it in items if it.get("id") != key_id]
        if len(new_items) != len(items):
            _save_keys(new_items)
            await _push_keys(new_items, allow_empty=(not new_items))
        store.unbind_key_id(key_id)
        return {"ok": True}

    # ---------- 三层声音库浏览、试听、两步炼制与改名 ----------

    @studio.get("/portal-api/voices")
    async def portal_list_voices(user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        owner = None if user["role"] == "admin" else user["username"]
        return {"public": _scan_tier("public"), "private": _scan_tier("private", owner), "pending": _scan_tier("pending", owner)}

    @studio.get("/portal-api/voices/audio/{tier}/{voice_id}")
    async def portal_voice_audio(tier: str, voice_id: str, user: dict[str, Any] = Depends(get_current_user)) -> FileResponse:
        vid, ad = _valid_vid(voice_id), _ad()
        if tier == "public":
            target = next((p for p in (ad / "drama3_fast" / f"{vid}.wav", ad / "public_hub" / f"{vid}.wav", ad / f"{vid}.wav") if p.is_file()), None)
        elif tier in ("private", "pending"):
            folder = ad / ("private_voices" if tier == "private" else "pending_voices")
            meta = (_read_json(folder / "private_meta.json").get(vid) or {}) if tier == "private" else _read_json(folder / f"{vid}_submission.json")
            _require_owner(user, str(meta.get("owner_username") or ""), "无权访问他人音色")
            target = (folder / f"{vid}.wav") if (folder / f"{vid}.wav").is_file() else None
        else:
            raise HTTPException(status_code=400, detail="无效声音库分类")
        if not target:
            raise HTTPException(status_code=404, detail="未找到音频文件")
        return FileResponse(str(target), media_type="audio/wav", filename=target.name)

    @studio.post("/portal-api/voices/refine")
    async def portal_refine_voice(
        start_sec: float | None = Query(default=None), end_sec: float | None = Query(default=None),
        remove_bgm: bool = Query(default=True), transcript: str = Query(default=""),
        file: UploadFile = File(...), user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        _ensure_upload(user)
        raw, rf_id = await _read_audio_upload(file), "rf_" + secrets.token_hex(8)
        rdir = _refine_root() / rf_id
        rdir.mkdir(parents=True, exist_ok=True)
        wav_path = rdir / "refined.wav"
        try:
            dur, sep = await asyncio.to_thread(_run_prepare_wav, raw, file.filename or "voice.mp3", wav_path, start_sec, end_sec, remove_bgm)
            tr = (transcript or "").strip() or await asyncio.to_thread(colab_ctrl._transcribe_wav_offline, wav_path)
        except ValueError as exc:
            shutil.rmtree(rdir, ignore_errors=True)
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            shutil.rmtree(rdir, ignore_errors=True)
            raise HTTPException(status_code=500, detail=f"干声炼制或识别台词失败：{exc}") from exc
        meta = {"refine_id": rf_id, "owner_username": user["username"], "duration_sec": round(dur, 2), "vocal_separated": bool(sep), "transcript": tr, "created_at": time.time()}
        _write_json(rdir / "meta.json", meta)
        return {"ok": True, **meta, "audio_url": f"/portal-api/voices/refine/{rf_id}/audio"}

    @studio.get("/portal-api/voices/refine/{refine_id}/audio")
    async def portal_refine_audio(refine_id: str, user: dict[str, Any] = Depends(get_current_user)) -> FileResponse:
        _, _, wav_path = _load_refine_item(refine_id, user)
        return FileResponse(str(wav_path), media_type="audio/wav", filename=f"{refine_id}.wav")

    @studio.post("/portal-api/voices/commit")
    async def portal_commit_voice(req: CommitRefinedVoiceReq, user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        _ensure_upload(user)
        rdir, meta, wav_path = _load_refine_item(req.refine_id, user)
        vid = _valid_vid(req.voice_id)
        target = "public_direct" if req.target in ("public_direct", "public_submit") else req.target
        if target not in ("private", "public_direct"):
            raise HTTPException(status_code=400, detail="无效保存目标")
        if not (tr := (req.transcript or meta.get("transcript") or "").strip()):
            raise HTTPException(status_code=400, detail="参考台词不能为空")
        res = await _commit_wav(wav_path, vid, (req.display_name or vid).strip()[:40], target, tr, float(meta.get("duration_sec") or _wav_duration(wav_path)), user)
        shutil.rmtree(rdir, ignore_errors=True)
        return res

    @studio.post("/portal-api/voices/upload")
    async def portal_upload_voice(
        voice_id: str = Query(...), display_name: str = Query(default=""), target: str = Query(default="public_direct"),
        transcript: str = Query(default=""), start_sec: float | None = Query(default=None), end_sec: float | None = Query(default=None),
        remove_bgm: bool = Query(default=True), file: UploadFile = File(...), user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        _ensure_upload(user)
        vid, eff_target = _valid_vid(voice_id), ("public_direct" if target in ("public_direct", "public_submit") else target)
        if eff_target not in ("private", "public_direct"):
            raise HTTPException(status_code=400, detail="无效保存目标")
        raw = await _read_audio_upload(file)
        tdir = _refine_root() / ("up_" + secrets.token_hex(6))
        tdir.mkdir(parents=True, exist_ok=True)
        tmp_wav = tdir / f"{vid}.wav"
        try:
            dur, _ = await asyncio.to_thread(_run_prepare_wav, raw, file.filename or "voice.mp3", tmp_wav, start_sec, end_sec, remove_bgm)
            tr = (transcript or "").strip() or await asyncio.to_thread(colab_ctrl._transcribe_wav_offline, tmp_wav)
            return await _commit_wav(tmp_wav, vid, (display_name or vid).strip()[:40], eff_target, tr, dur, user)
        except HTTPException:
            raise
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            raise HTTPException(status_code=500, detail=f"炼制或识别台词失败：{exc}") from exc
        finally:
            shutil.rmtree(tdir, ignore_errors=True)

    @studio.patch("/portal-api/voices/{tier}/{voice_id}")
    async def portal_rename_voice(tier: str, voice_id: str, req: RenameVoiceReq, user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        if tier not in ("public", "private"):
            raise HTTPException(status_code=400, detail="仅支持修改 public 或 private 音色")
        old_id = _valid_vid(voice_id, "原音色 ID")
        new_id = _valid_vid(req.new_voice_id if req.new_voice_id is not None else old_id, "新音色 ID")
        ad, pub_ids = _ad(), {v["voice_id"] for v in _scan_tier("public")}

        if tier == "private":
            folder, sub_name, meta_p = ad / "private_voices", "private_voices", ad / "private_voices" / "private_meta.json"
            if not (folder / f"{old_id}.wav").is_file():
                raise HTTPException(status_code=404, detail="未找到该私有音色")
            meta = _read_json(meta_p)
            old_m = meta.get(old_id) if isinstance(meta.get(old_id), dict) else {}
            owner = str(old_m.get("owner_username") or "")
            _require_owner(user, owner, "无权修改他人的私有音色")
            if new_id != old_id and (new_id in pub_ids or (folder / f"{new_id}.wav").is_file()):
                raise HTTPException(status_code=409, detail=f"目标音色 ID「{new_id}」已被占用")
        else:
            if not (found := next(((sn, f) for sn, f in (("drama3_fast", ad / "drama3_fast"), ("public_hub", ad / "public_hub"), ("", ad)) if (f / f"{old_id}.wav").is_file()), None)):
                raise HTTPException(status_code=404, detail="未找到该公共音色")
            sub_name, folder, meta_p = found[0], found[1], ad / "voices_meta.json"
            meta = _read_json(meta_p)
            container = meta["voices"] if isinstance(meta.get("voices"), dict) else meta
            old_m = container.get(old_id)
            owner = str(old_m.get("owner_username") or "") if isinstance(old_m, dict) else ""
            _require_owner(user, owner, "仅管理员或该音色上传者可修改公共音色")
            if new_id != old_id and new_id in pub_ids:
                raise HTTPException(status_code=409, detail=f"目标公共音色 ID「{new_id}」已存在")

        if new_id != old_id:
            os.replace(folder / f"{old_id}.wav", folder / f"{new_id}.wav")
            for suf in ("_transcript.txt", ".txt"):
                if (folder / f"{old_id}{suf}").is_file():
                    os.replace(folder / f"{old_id}{suf}", folder / f"{new_id}{suf}")
            if tier == "private":
                store.unbind_private_voice(old_id)
                if owner:
                    store.bind_private_voice(owner, new_id)

        dst_wav = folder / f"{new_id}.wav"
        dst_txt = next((p for p in (folder / f"{new_id}_transcript.txt", folder / f"{new_id}.txt") if p.is_file()), None)
        if tier == "private":
            new_dname = (req.display_name if req.display_name is not None else str(old_m.get("display_name") or new_id)).strip()[:40] or new_id
            if new_id != old_id:
                meta.pop(old_id, None)
            meta[new_id] = {"voice_id": new_id, "display_name": new_dname, "owner_username": owner or user["username"], "updated_at": time.time()}
        else:
            old_dn = str(old_m.get("title") or old_m.get("name") or old_id) if isinstance(old_m, dict) else (old_m.strip() if isinstance(old_m, str) and old_m.strip() else old_id)
            new_dname = (req.display_name if req.display_name is not None else old_dn).strip()[:40] or new_id
            entry = {**(old_m if isinstance(old_m, dict) else {"languages": ["zh"]}), "title": new_dname, "name": new_dname, **({"owner_username": owner} if owner else {})}
            if new_id != old_id:
                container.pop(old_id, None)
            container[new_id] = entry
        _write_json(meta_p, meta)

        hot = await colab_ctrl._hot_sync_voice_to_colab(new_id, dst_wav, dst_txt, delete=False, subdir=sub_name, delete_voice_ids=[old_id] if new_id != old_id else None, sync_meta=(tier == "public"))
        return {"ok": True, "voice_id": new_id, "display_name": new_dname, "hot_reloaded": hot, "message": f"{'私有' if tier == 'private' else '公共'}音色已更新为「{new_dname} ({new_id})」" + ("并已热生效" if hot else "")}

    @studio.post("/portal-api/voices/private/{voice_id}/submit-public")
    async def portal_submit_public(voice_id: str, req: SubmitPublicReq, user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        vid, priv_dir = _valid_vid(voice_id), _ad() / "private_voices"
        src_wav, src_txt = priv_dir / f"{vid}.wav", priv_dir / f"{vid}_transcript.txt"
        if not src_wav.is_file():
            raise HTTPException(status_code=404, detail="未找到该私有音色")
        meta = _read_json(priv_dir / "private_meta.json").get(vid) or {}
        _require_owner(user, str(meta.get("owner_username") or ""), "只能发布自己的私有音色")
        tr = src_txt.read_text(encoding="utf-8", errors="replace").strip() if src_txt.is_file() else ""
        res = await _commit_wav(src_wav, vid, (req.display_name or meta.get("display_name") or vid).strip()[:40], "public_direct", tr, _wav_duration(src_wav), user)
        return {"ok": True, "voice_id": vid, "display_name": res["display_name"], "hot_reloaded": res["hot_reloaded"]}

    @studio.delete("/portal-api/voices/private/{voice_id}")
    async def portal_delete_private(voice_id: str, user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        vid, priv_dir = _valid_vid(voice_id), _ad() / "private_voices"
        meta_p, meta = priv_dir / "private_meta.json", _read_json(priv_dir / "private_meta.json")
        m = meta.get(vid) if isinstance(meta.get(vid), dict) else {}
        _require_owner(user, str(m.get("owner_username") or ""), "只能删除自己名下的私有音色")
        for fn in (f"{vid}.wav", f"{vid}_transcript.txt", f"{vid}.txt"):
            (priv_dir / fn).unlink(missing_ok=True)
        if meta.pop(vid, None) is not None:
            _write_json(meta_p, meta)
        store.unbind_private_voice(vid)
        await _upstream_admin("DELETE", f"/v1/voices/private/{vid}")
        return {"ok": True}

    @studio.post("/portal-api/admin/pending/{voice_id}/approve")
    async def portal_approve_pending(voice_id: str, _a: dict[str, Any] = Depends(require_admin)) -> dict[str, Any]:
        vid, ad = _valid_vid(voice_id), _ad()
        pend_dir, fast_dir = ad / "pending_voices", ad / "drama3_fast"
        src_wav, src_txt, src_sub = pend_dir / f"{vid}.wav", pend_dir / f"{vid}_transcript.txt", pend_dir / f"{vid}_submission.json"
        if not src_wav.is_file():
            raise HTTPException(status_code=404, detail="未找到该待审核投稿")
        fast_dir.mkdir(parents=True, exist_ok=True)
        dst_wav, dst_txt = fast_dir / f"{vid}.wav", fast_dir / f"{vid}_transcript.txt"
        shutil.move(str(src_wav), str(dst_wav))
        if src_txt.is_file():
            shutil.move(str(src_txt), str(dst_txt))
        dname = str(_read_json(src_sub).get("display_name") or vid)
        src_sub.unlink(missing_ok=True)
        meta_p, meta = ad / "voices_meta.json", _read_json(ad / "voices_meta.json")
        (meta["voices"] if isinstance(meta.get("voices"), dict) else meta)[vid] = {"name": dname, "lang": "zh"}
        _write_json(meta_p, meta)
        r_ap = await _upstream_admin("POST", f"/v1/admin/voices/pending/{vid}/approve", timeout=120.0)
        if not r_ap or r_ap.status_code != 200:
            await colab_ctrl._hot_sync_voice_to_colab(vid, dst_wav, dst_txt if dst_txt.is_file() else None, delete=False)
        return {"ok": True, "voice_id": vid}

    @studio.delete("/portal-api/admin/pending/{voice_id}")
    async def portal_reject_pending(voice_id: str, _a: dict[str, Any] = Depends(require_admin)) -> dict[str, Any]:
        vid, pend_dir = _valid_vid(voice_id), _ad() / "pending_voices"
        for fn in (f"{vid}.wav", f"{vid}_transcript.txt", f"{vid}_submission.json"):
            (pend_dir / fn).unlink(missing_ok=True)
        await _upstream_admin("DELETE", f"/v1/admin/voices/pending/{vid}")
        return {"ok": True}

    @studio.delete("/portal-api/admin/public/{voice_id}")
    async def portal_delete_public(voice_id: str, _a: dict[str, Any] = Depends(require_admin)) -> dict[str, Any]:
        vid, ad = _valid_vid(voice_id), _ad()
        for folder in (ad / "drama3_fast", ad / "public_hub", ad):
            for fn in (f"{vid}.wav", f"{vid}_transcript.txt", f"{vid}.txt"):
                (folder / fn).unlink(missing_ok=True)
        await colab_ctrl._hot_sync_voice_to_colab(vid, None, None, delete=True)
        return {"ok": True}

    @studio.post("/portal-api/tts-preview")
    async def portal_tts_preview(req: TTSPreviewReq, _u: dict[str, Any] = Depends(get_current_user)) -> Response:
        if not colab_ctrl.tts_base_url:
            raise HTTPException(status_code=503, detail="未配置 Drama 3 上游地址")
        if not (text := (req.text or "").strip()):
            raise HTTPException(status_code=400, detail="试听文本不能为空")
        payload = {"text": text[:200], "format": "mp3", "streaming": False, "prosody": {"speed": max(0.5, min(2.0, float(req.speed or 1.0)))}, **({"reference_id": req.voice_id.strip()} if req.voice_id.strip() else {})}
        hdrs = {"Content-Type": "application/json", **({"Authorization": f"Bearer {_admin_key()}"} if _admin_key() else {})}
        try:
            r = await _http().post(f"{colab_ctrl.tts_base_url}/v1/tts", headers=hdrs, json=payload, timeout=60.0)
        except Exception:
            raise HTTPException(status_code=503, detail="Colab TTS 当前未开机或未响应")
        if r.status_code != 200:
            raise HTTPException(status_code=r.status_code, detail=r.text[:240])
        return Response(content=r.content, media_type=r.headers.get("content-type", "audio/mpeg"))

    # ---------- 高危宿主机运维与关机路由永远 403 + 白名单透明反代 ----------

    async def _block_high_risk() -> JSONResponse:
        return JSONResponse(status_code=403, content={"detail": "高危宿主机运维与关机接口已禁用"})

    for blocked_path in _BLOCKED_ADMIN_PATHS:
        studio.add_api_route(blocked_path, _block_high_risk, methods=["GET", "POST", "PUT", "DELETE", "PATCH"])

    async def _proxy(request: Request, *, backup: bool = False, read_timeout: float = 120.0) -> Response:
        if not colab_ctrl.tts_base_url:
            return JSONResponse(status_code=503, content={"detail": "TTS 服务尚未配置"})
        url = f"{colab_ctrl.tts_base_url}/{request.url.path.lstrip('/')}" + (f"?{request.url.query}" if request.url.query else "")
        fwd_hdrs = {k: v for k, v in request.headers.items() if k.lower() not in _STRIP_REQ_HDRS}
        try:
            up = await _http().request(request.method, url, headers=fwd_hdrs, content=(await request.body()) or None, timeout=httpx.Timeout(connect=10.0, read=read_timeout, write=60.0, pool=10.0))
        except Exception:
            return JSONResponse(status_code=503, content={"detail": "Colab TTS 当前未开机，请稍后再试"})
        if backup and 200 <= up.status_code < 300 and hasattr(colab_ctrl, "schedule_backup_from_colab"):
            colab_ctrl.schedule_backup_from_colab()
        return Response(content=up.content, status_code=up.status_code, headers={k: v for k, v in up.headers.items() if k.lower() not in _STRIP_RESP_HDRS}, media_type=up.headers.get("content-type"))

    async def _p_plain(r: Request) -> Response: return await _proxy(r)
    async def _p_bak(r: Request) -> Response: return await _proxy(r, backup=(r.method != "GET"))
    async def _p_slow(r: Request) -> Response: return await _proxy(r, backup=True, read_timeout=240.0)
    async def _p_clone(r: Request) -> Response: return await _proxy(r, read_timeout=180.0)

    for path, methods, handler in [
        ("/admin", ["GET"], _p_plain), ("/admin/", ["GET"], _p_plain), ("/v1/auth/me", ["GET"], _p_plain),
        ("/v1/admin/keys", ["GET", "POST"], _p_bak), ("/v1/admin/keys/{key_id}", ["PATCH", "DELETE"], _p_bak),
        ("/v1/voices/library", ["GET"], _p_plain), ("/v1/admin/voices/temp", ["GET"], _p_plain),
        ("/v1/voices/private", ["POST"], _p_slow), ("/v1/voices/submit-public", ["POST"], _p_slow), ("/v1/voices/sync-public", ["POST"], _p_slow),
        ("/v1/voices/private/{voice_id}", ["DELETE"], _p_bak), ("/v1/admin/voices/clone-temp", ["POST"], _p_clone), ("/v1/admin/voices/temp/{voice_id}", ["DELETE"], _p_plain),
        ("/v1/admin/voices/pending/{voice_id}/approve", ["POST"], _p_slow), ("/v1/admin/voices/pending/{voice_id}", ["DELETE"], _p_slow),
        ("/v1/tts", ["POST"], _p_plain), ("/v1/tts/clone", ["POST"], _p_plain), ("/v1/audio/speech", ["POST"], _p_plain),
        ("/v1/health", ["GET"], _p_plain), ("/v1/voices", ["GET"], _p_plain), ("/voices", ["GET"], _p_plain),
        ("/v1/models", ["GET"], _p_plain), ("/v1/references/list", ["GET"], _p_plain),
        ("/model", ["GET"], _p_plain), ("/v1/model", ["GET"], _p_plain), ("/model/{model_id}", ["GET"], _p_plain), ("/v1/model/{model_id}", ["GET"], _p_plain),
    ]:
        studio.add_api_route(path, handler, methods=methods)
    return studio
