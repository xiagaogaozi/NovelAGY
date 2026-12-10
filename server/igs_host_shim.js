/**
 * NovelAGY 虚拟酒馆宿主壳（IGS Host Shim）
 *
 * 在不修改作者原版 `igs.bundle.js` 的前提下，向页面注入兼容的：
 * - window.SillyTavern.getContext()
 * - window.TavernHelper
 * - 隐藏标准酒馆 DOM（#chat / #send_textarea / #send_but / #extensions_settings2）
 * - 自动补全反向代理路径前缀（如 /novelagy）与鉴权头的 fetch / XHR 拦截器
 * - 与 NovelAGY 后端 Antigravity ACP 引擎及中间 AGY 对话页的双向实时同步
 */
(function initNovelAgyIgsHostShim() {
  'use strict';

  const cfg = window.__NOVELAGY_IGS_BOOT__ || {};
  const BASE = String(cfg.basePrefix || '').replace(/\/+$/, '');
  const TOKEN = String(cfg.token || '');
  let currentSessionId = String(cfg.sessionId || '');
  let currentModel = String(cfg.model || '');

  // 1. 透明改写相对路径请求（兼容 /novelagy 反向代理前缀与鉴权头）
  const REWRITE_PREFIXES = ['/api/', '/user/', '/proxy/', '/igs-dist/', '/igs-host/', '/characters/'];
  function rewriteUrl(rawUrl) {
    if (typeof rawUrl !== 'string') return rawUrl;
    if (BASE && REWRITE_PREFIXES.some((p) => rawUrl.startsWith(p))) {
      return BASE + rawUrl;
    }
    return rawUrl;
  }

  function isOurBackendUrl(url) {
    if (typeof url !== 'string') return false;
    if (url.startsWith('/') && !url.startsWith('//')) return true;
    try {
      const parsed = new URL(url, window.location.origin);
      return parsed.origin === window.location.origin;
    } catch {
      return false;
    }
  }

  const origFetch = window.fetch.bind(window);
  window.fetch = function patchedFetch(input, init) {
    let target = input;
    let nextInit = init ? { ...init } : {};
    if (typeof input === 'string') {
      target = rewriteUrl(input);
    } else if (input && typeof input === 'object' && typeof input.url === 'string') {
      const urlObj = new URL(input.url, window.location.origin);
      if (urlObj.origin === window.location.origin && BASE && REWRITE_PREFIXES.some((p) => urlObj.pathname.startsWith(p))) {
        const rewritten = urlObj.origin + BASE + urlObj.pathname + urlObj.search + urlObj.hash;
        target = new Request(rewritten, input);
      }
    }
    const urlStr = typeof target === 'string' ? target : (target && target.url) || '';
    if (TOKEN && isOurBackendUrl(urlStr)) {
      const headers = new Headers(nextInit.headers || (target && target.headers) || undefined);
      if (!headers.has('Authorization')) {
        headers.set('Authorization', 'Bearer ' + TOKEN);
      }
      nextInit.headers = headers;
      if (!nextInit.credentials) nextInit.credentials = 'same-origin';
    }
    return origFetch(target, nextInit);
  };

  const origXhrOpen = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function patchedXhrOpen(method, url, ...rest) {
    const rewritten = typeof url === 'string' ? rewriteUrl(url) : url;
    this.__novelagyUrl = rewritten;
    return origXhrOpen.call(this, method, rewritten, ...rest);
  };
  const origXhrSend = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.send = function patchedXhrSend(body) {
    try {
      if (TOKEN && isOurBackendUrl(this.__novelagyUrl)) {
        this.setRequestHeader('Authorization', 'Bearer ' + TOKEN);
      }
    } catch (_) {}
    return origXhrSend.call(this, body);
  };

  // 2. 事件总线（严格兼容 SillyTavern eventSource 与 eventTypes）
  const EVENT_TYPES = Object.freeze({
    APP_READY: 'app_ready',
    CHAT_CHANGED: 'chat_id_changed',
    CHAT_LOADED: 'chatLoaded',
    GENERATION_STARTED: 'generation_started',
    GENERATION_STOPPED: 'generation_stopped',
    GENERATION_ENDED: 'generation_ended',
    GENERATION_AFTER_COMMANDS: 'GENERATION_AFTER_COMMANDS',
    CHAT_COMPLETION_PROMPT_READY: 'chat_completion_prompt_ready',
    MESSAGE_SENT: 'message_sent',
    MESSAGE_RECEIVED: 'message_received',
    MESSAGE_UPDATED: 'message_updated',
    MESSAGE_EDITED: 'message_edited',
    MESSAGE_DELETED: 'message_deleted',
    MESSAGE_SWIPED: 'message_swiped',
    WORLDINFO_ENTRIES_LOADED: 'worldinfo_entries_loaded',
    STREAM_TOKEN_RECEIVED: 'stream_token_received',
  });

  const listeners = new Map();
  const eventSource = {
    on(name, fn) {
      if (typeof fn !== 'function') return eventSource;
      if (!listeners.has(name)) listeners.set(name, new Set());
      listeners.get(name).add(fn);
      return eventSource;
    },
    once(name, fn) {
      if (typeof fn !== 'function') return eventSource;
      const wrapper = (...args) => {
        eventSource.removeListener(name, wrapper);
        return fn(...args);
      };
      return eventSource.on(name, wrapper);
    },
    removeListener(name, fn) {
      const set = listeners.get(name);
      if (set) set.delete(fn);
      return eventSource;
    },
    off(name, fn) {
      return eventSource.removeListener(name, fn);
    },
    emit(name, ...args) {
      const set = listeners.get(name);
      if (!set || set.size === 0) return;
      for (const fn of [...set]) {
        try {
          fn(...args);
        } catch (err) {
          console.warn('[NovelAGY IGS Shim] listener error on', name, err);
        }
      }
    },
  };

  // 3. 运行时状态
  let chat = Array.isArray(cfg.initialChat) ? cfg.initialChat : [];
  let chatMetadata = (cfg.initialMetadata && typeof cfg.initialMetadata === 'object') ? cfg.initialMetadata : {};
  let card = (cfg.initialCard && typeof cfg.initialCard === 'object') ? cfg.initialCard : {};
  let worldFiles = Array.isArray(cfg.initialWorldFiles) ? cfg.initialWorldFiles : [];
  const extensionPrompts = {};
  const injectedPromptMap = new Map();
  let isGenerating = false;
  let activeAbortController = null;
  let saveMetaTimer = null;

  // 4. 维护隐藏的 SillyTavern 标准 DOM（供 IGS DOM 读取器与发送通道兼容）
  function ensureDomSkeleton() {
    let root = document.getElementById('novelagy-st-dom');
    if (root) return root;
    root = document.createElement('div');
    root.id = 'novelagy-st-dom';
    root.style.cssText = 'position:fixed;left:-99999px;top:0;width:1px;height:1px;overflow:hidden;pointer-events:none;';
    root.innerHTML = `
      <div id="chat"></div>
      <textarea id="send_textarea"></textarea>
      <button id="send_but" type="button"></button>
      <button id="mes_stop" type="button"></button>
      <div id="extensions_settings2"></div>
      <div id="extensionsMenu"></div>
    `;
    document.body.appendChild(root);

    const sendBtn = root.querySelector('#send_but');
    const textarea = root.querySelector('#send_textarea');
    const stopBtn = root.querySelector('#mes_stop');
    sendBtn.addEventListener('click', () => {
      const text = String(textarea.value || '').trim();
      if (!text) return;
      textarea.value = '';
      runGeneration({ userText: text, mode: 'normal' });
    });
    stopBtn.addEventListener('click', () => {
      abortGeneration();
    });
    return root;
  }

  function escapeHtml(str) {
    return String(str || '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  function syncChatDom() {
    const root = ensureDomSkeleton();
    const chatEl = root.querySelector('#chat');
    if (!chatEl) return;
    chatEl.innerHTML = '';
    chat.forEach((m, idx) => {
      const div = document.createElement('div');
      div.className = 'mes';
      div.setAttribute('mesid', String(idx));
      div.setAttribute('is_user', m.is_user ? 'true' : 'false');
      div.setAttribute('is_system', m.is_system ? 'true' : 'false');
      div.setAttribute('ch_name', String(m.name || ''));
      div.innerHTML = `<div class="mes_block"><div class="name_text">${escapeHtml(m.name || '')}</div><div class="mes_text">${escapeHtml(m.mes || '')}</div></div>`;
      chatEl.appendChild(div);
    });
  }

  function updateSingleMessageDom(index) {
    const root = ensureDomSkeleton();
    const chatEl = root.querySelector('#chat');
    if (!chatEl || !chat[index]) return;
    const m = chat[index];
    let el = chatEl.querySelector(`.mes[mesid="${index}"]`);
    if (!el) {
      syncChatDom();
      return;
    }
    const textEl = el.querySelector('.mes_text');
    if (textEl) textEl.textContent = String(m.mes || '');
  }

  // 5. 持久化到 NovelAGY 后端 igs/<session_id>/
  async function persistChat() {
    if (!currentSessionId) return;
    syncChatDom();
    try {
      await fetch(`/api/igs/sessions/${encodeURIComponent(currentSessionId)}/chat`, {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ chat }),
      });
    } catch (err) {
      console.warn('[NovelAGY IGS Shim] saveChat failed:', err);
    }
  }

  async function persistMetadata() {
    if (!currentSessionId) return;
    try {
      await fetch(`/api/igs/sessions/${encodeURIComponent(currentSessionId)}/metadata`, {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ metadata: chatMetadata }),
      });
    } catch (err) {
      console.warn('[NovelAGY IGS Shim] saveMetadata failed:', err);
    }
  }

  function persistMetadataDebounced() {
    if (saveMetaTimer) clearTimeout(saveMetaTimer);
    saveMetaTimer = setTimeout(() => {
      saveMetaTimer = null;
      persistMetadata();
    }, 350);
  }

  // 6. 汇总 IGS 注入的所有提示词（prompt-injector.js -> setExtensionPrompt / injectPrompts）
  function collectInjectedPrompts() {
    const blocks = [];
    for (const [k, v] of Object.entries(extensionPrompts)) {
      if (v && typeof v.value === 'string' && v.value.trim()) {
        blocks.push({ id: k, position: v.position || 0, depth: v.depth || 0, content: v.value.trim() });
      }
    }
    for (const [k, v] of injectedPromptMap.entries()) {
      if (v && typeof v.content === 'string' && v.content.trim()) {
        blocks.push({ id: k, position: v.position || 'in_chat', depth: v.depth || 0, content: v.content.trim() });
      }
    }
    return blocks;
  }

  // 7. 驱动 Antigravity ACP 主生成（流式更新 IGS）
  function postNativeMessage(type, payload) {
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.novelagyIgs) {
        window.webkit.messageHandlers.novelagyIgs.postMessage({ type, ...(payload || {}) });
      }
    } catch (_) {}
  }

  async function abortGeneration() {
    if (activeAbortController) {
      try { activeAbortController.abort(); } catch (_) {}
      activeAbortController = null;
    }
    if (currentSessionId) {
      try {
        await fetch(`/api/igs/sessions/${encodeURIComponent(currentSessionId)}/abort`, { method: 'POST' });
      } catch (_) {}
    }
    if (isGenerating) {
      isGenerating = false;
      eventSource.emit(EVENT_TYPES.GENERATION_STOPPED);
      eventSource.emit(EVENT_TYPES.GENERATION_ENDED);
    }
  }

  async function runGeneration({ userText = '', mode = 'normal' } = {}) {
    if (!currentSessionId) return { ok: false, reason: 'no-session' };
    if (isGenerating) return { ok: false, reason: 'already-generating' };

    const charName = String(card.character_name || card.name || currentSessionId);
    const userName = String(card.user_name || 'User');

    if (mode === 'normal' && userText) {
      const userMsg = {
        name: userName,
        is_user: true,
        is_system: false,
        send_date: Date.now(),
        mes: userText,
        swipe_id: 0,
        swipes: [userText],
        swipe_info: [{}],
        extra: {},
      };
      chat.push(userMsg);
      const userIdx = chat.length - 1;
      await persistChat();
      eventSource.emit(EVENT_TYPES.MESSAGE_SENT, userIdx);
    }

    isGenerating = true;
    activeAbortController = new AbortController();
    eventSource.emit(EVENT_TYPES.GENERATION_STARTED, mode, {}, false);
    postNativeMessage('generation_state', { running: true, sessionId: currentSessionId });

    // 触发 CHAT_COMPLETION_PROMPT_READY，让随身系统/Origin/战斗引擎有机会注入本轮提示词
    const promptPayload = {
      chat: chat.slice(-12).map((m) => ({ role: m.is_user ? 'user' : 'assistant', content: String(m.mes || '') })),
      dryRun: false,
    };
    eventSource.emit(EVENT_TYPES.CHAT_COMPLETION_PROMPT_READY, promptPayload);

    // 准备 AI 占位楼层（若是 swipe/regenerate 则挂在最后一楼的新 swipe 上）
    let targetIdx = chat.length;
    let isSwipe = (mode === 'swipe' || mode === 'regenerate') && chat.length > 0 && !chat[chat.length - 1].is_user;
    if (isSwipe) {
      targetIdx = chat.length - 1;
      const m = chat[targetIdx];
      if (!Array.isArray(m.swipes)) m.swipes = [String(m.mes || '')];
      m.swipes.push('');
      m.swipe_id = m.swipes.length - 1;
      m.mes = '';
    } else {
      chat.push({
        name: charName,
        is_user: false,
        is_system: false,
        send_date: Date.now(),
        mes: '',
        swipe_id: 0,
        swipes: [''],
        swipe_info: [{}],
        extra: {},
      });
      targetIdx = chat.length - 1;
    }
    syncChatDom();

    let accumulated = '';
    try {
      const injectedPrompts = collectInjectedPrompts();
      const extraSystem = promptPayload.chat
        .filter((x) => x.role === 'system' && x.content)
        .map((x) => x.content);

      const resp = await fetch(`/api/igs/sessions/${encodeURIComponent(currentSessionId)}/generate`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        signal: activeAbortController.signal,
        body: JSON.stringify({
          user_text: userText,
          mode,
          model: currentModel,
          injected_prompts: injectedPrompts,
          extra_system: extraSystem,
        }),
      });

      if (!resp.ok || !resp.body) {
        const errTxt = await resp.text().catch(() => `HTTP ${resp.status}`);
        throw new Error(errTxt.slice(0, 240));
      }

      const reader = resp.body.getReader();
      const decoder = new TextDecoder('utf-8');
      let buf = '';

      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        buf += decoder.decode(value, { stream: true });
        const parts = buf.split('\n\n');
        buf = parts.pop() || '';
        for (const chunk of parts) {
          const line = chunk.split('\n').find((l) => l.startsWith('data:'));
          if (!line) continue;
          const raw = line.slice(5).trim();
          if (!raw) continue;
          let ev = null;
          try { ev = JSON.parse(raw); } catch { continue; }
          if (ev.type === 'text_delta' && ev.text) {
            accumulated += ev.text;
            chat[targetIdx].mes = accumulated;
            chat[targetIdx].swipes[chat[targetIdx].swipe_id] = accumulated;
            updateSingleMessageDom(targetIdx);
            eventSource.emit(EVENT_TYPES.STREAM_TOKEN_RECEIVED, accumulated);
          } else if (ev.type === 'done') {
            if (typeof ev.final_text === 'string' && ev.final_text) {
              accumulated = ev.final_text;
              chat[targetIdx].mes = accumulated;
              chat[targetIdx].swipes[chat[targetIdx].swipe_id] = accumulated;
            }
          } else if (ev.type === 'error') {
            throw new Error(ev.message || 'AGY 生成失败');
          }
        }
      }

      await persistChat();
      if (isSwipe) {
        eventSource.emit(EVENT_TYPES.MESSAGE_SWIPED, targetIdx);
      }
      eventSource.emit(EVENT_TYPES.MESSAGE_RECEIVED, targetIdx);
      return { ok: true, messageId: targetIdx };
    } catch (err) {
      if (err && err.name === 'AbortError') {
        eventSource.emit(EVENT_TYPES.GENERATION_STOPPED);
        return { ok: false, reason: 'aborted' };
      }
      console.error('[NovelAGY IGS Shim] generate error:', err);
      const errMsg = `⚠️ 生成失败：${(err && err.message) || err}`;
      if (!accumulated) {
        chat[targetIdx].mes = errMsg;
        chat[targetIdx].swipes[chat[targetIdx].swipe_id] = errMsg;
        await persistChat();
      }
      if (window.toastr && typeof window.toastr.error === 'function') {
        window.toastr.error(errMsg, 'NovelAGY');
      }
      return { ok: false, reason: String(err && err.message || err) };
    } finally {
      isGenerating = false;
      activeAbortController = null;
      eventSource.emit(EVENT_TYPES.GENERATION_ENDED);
      postNativeMessage('generation_state', { running: false, sessionId: currentSessionId });
    }
  }

  // 8. 构建 SillyTavern.getContext()
  const powerUserSettings = {
    persona_description: '',
    persona_description_position: 0,
  };

  function buildCharacterObject() {
    const name = String(card.character_name || card.name || currentSessionId || 'Character');
    return {
      name,
      avatar: `${currentSessionId || 'default'}.png`,
      description: String(card.description || ''),
      personality: String(card.personality || ''),
      scenario: String(card.scenario || ''),
      first_mes: String(card.first_mes || ''),
      data: {
        name,
        description: String(card.description || ''),
        personality: String(card.personality || ''),
        scenario: String(card.scenario || ''),
        first_mes: String(card.first_mes || ''),
        system_prompt: String(card.system_prompt || ''),
        character_book: {
          name: `${name} 世界书`,
          entries: worldFiles.map((w, i) => ({
            uid: i,
            key: [w.title],
            comment: w.title,
            content: w.content,
            enabled: true,
          })),
        },
      },
    };
  }

  const contextObj = {
    get chat() { return chat; },
    set chat(v) { if (Array.isArray(v)) { chat = v; syncChatDom(); } },
    get chatMetadata() { return chatMetadata; },
    set chatMetadata(v) { if (v && typeof v === 'object') chatMetadata = v; },
    get chatId() { return currentSessionId; },
    get name1() { return String(card.user_name || 'User'); },
    get name2() { return String(card.character_name || card.name || currentSessionId || 'Character'); },
    get characters() { return [buildCharacterObject()]; },
    characterId: 0,
    groupId: null,
    eventSource,
    eventTypes: EVENT_TYPES,
    event_types: EVENT_TYPES,
    extensionPrompts,
    powerUserSettings,
    getCurrentChatId: () => currentSessionId || null,
    getRequestHeaders: () => ({
      'Content-Type': 'application/json',
      ...(TOKEN ? { Authorization: 'Bearer ' + TOKEN } : {}),
    }),
    saveChat: () => persistChat(),
    saveMetadata: () => persistMetadata(),
    saveMetadataDebounced: () => persistMetadataDebounced(),
    updateMessageBlock: (idx) => updateSingleMessageDom(idx),
    setExtensionPrompt(key, value, position = 1, depth = 0, scan = false, role = 0) {
      if (!value) {
        delete extensionPrompts[key];
      } else {
        extensionPrompts[key] = { value: String(value), position, depth, scan, role };
      }
    },
    async generateRaw({ prompt = '', systemPrompt = '' } = {}) {
      const resp = await fetch('/api/backends/chat-completions/generate', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          chat_completion_source: 'custom',
          custom_url: 'novelagy://acp',
          messages: [
            ...(systemPrompt ? [{ role: 'system', content: systemPrompt }] : []),
            { role: 'user', content: String(prompt || '') },
          ],
        }),
      });
      const data = await resp.json();
      return data?.choices?.[0]?.message?.content || '';
    },
    async generateQuietPrompt(quietPrompt) {
      return contextObj.generateRaw({ prompt: quietPrompt });
    },
    stopGeneration: () => abortGeneration(),
  };

  window.SillyTavern = {
    getContext: () => contextObj,
  };
  window.eventSource = eventSource;
  window.event_types = EVENT_TYPES;
  window.power_user = powerUserSettings;

  // 轻量 toastr 兜底，避免提示报错
  if (!window.toastr) {
    const showToast = (msg, title, bg) => {
      const div = document.createElement('div');
      div.style.cssText = `position:fixed;top:16px;right:16px;z-index:2147483647;max-width:320px;padding:10px 14px;border-radius:10px;background:${bg};color:#fff;font:13px/1.4 -apple-system,sans-serif;box-shadow:0 8px 24px rgba(0,0,0,.35);`;
      div.textContent = title ? `[${title}] ${msg}` : String(msg);
      document.body.appendChild(div);
      setTimeout(() => div.remove(), 3500);
    };
    window.toastr = {
      info: (m, t) => showToast(m, t, 'rgba(37,99,235,.92)'),
      success: (m, t) => showToast(m, t, 'rgba(22,163,74,.92)'),
      warning: (m, t) => showToast(m, t, 'rgba(217,119,6,.92)'),
      error: (m, t) => showToast(m, t, 'rgba(220,38,38,.92)'),
    };
  }

  // 9. 构建 TavernHelper（酒馆助手 API 兼容子集）
  window.TavernHelper = {
    getLastMessageId: () => Math.max(0, chat.length - 1),
    getChatMessages(range = '0-{{last_message_id}}', options = {}) {
      const total = chat.length;
      if (total === 0) return [];
      const last = total - 1;
      const opts = (options && typeof options === 'object') ? options : {};
      const resolveIndex = (rawVal) => {
        const n = parseInt(String(rawVal).trim(), 10);
        if (Number.isNaN(n)) return 0;
        return n < 0 ? Math.max(0, total + n) : Math.min(last, n);
      };

      let start = 0;
      let end = last;
      if (typeof range === 'number') {
        start = resolveIndex(range);
        end = start;
      } else {
        const spec = String(range).replace(/\{\{last_message_id\}\}/g, String(last)).trim();
        const rangeMatch = spec.match(/^(-?\d+)\s*-\s*(-?\d+)$/);
        if (rangeMatch) {
          start = resolveIndex(rangeMatch[1]);
          end = resolveIndex(rangeMatch[2]);
          if (start > end) { const t = start; start = end; end = t; }
        } else if (/^-?\d+$/.test(spec)) {
          start = resolveIndex(spec);
          end = start;
        }
      }

      const hideState = String(opts.hide_state || 'all').toLowerCase();
      const roleFilter = String(opts.role || 'all').toLowerCase();
      const out = [];
      for (let i = start; i <= end && i < total; i += 1) {
        const m = chat[i];
        const isHidden = Boolean(m.is_system);
        const role = m.is_user ? 'user' : (m.is_system ? 'system' : 'assistant');
        if (hideState === 'hidden' && !isHidden) continue;
        if (hideState === 'unhidden' && isHidden) continue;
        if (roleFilter !== 'all' && role !== roleFilter) continue;
        out.push({
          message_id: i,
          name: m.name || '',
          role,
          is_hidden: isHidden,
          message: String(m.mes || ''),
          swipe_id: Number(m.swipe_id || 0),
          swipes: Array.isArray(m.swipes) ? [...m.swipes] : [String(m.mes || '')],
          data: m.extra || {},
        });
      }
      return out;
    },
    async setChatMessages(updates) {
      if (!Array.isArray(updates)) return;
      for (const item of updates) {
        const idx = Number(item.message_id);
        if (!Number.isInteger(idx) || idx < 0 || idx >= chat.length) continue;
        if (typeof item.message === 'string') {
          chat[idx].mes = item.message;
          const sid = Number(chat[idx].swipe_id || 0);
          if (Array.isArray(chat[idx].swipes) && sid >= 0 && sid < chat[idx].swipes.length) {
            chat[idx].swipes[sid] = item.message;
          }
        }
        if (item.data && typeof item.data === 'object') {
          chat[idx].extra = { ...(chat[idx].extra || {}), ...item.data };
        }
        updateSingleMessageDom(idx);
        eventSource.emit(EVENT_TYPES.MESSAGE_EDITED, idx);
      }
      await persistChat();
    },
    injectPrompts(prompts) {
      if (!Array.isArray(prompts)) return;
      for (const p of prompts) {
        if (p && p.id) injectedPromptMap.set(String(p.id), p);
      }
    },
    uninjectPrompts(ids) {
      if (!Array.isArray(ids)) return;
      for (const id of ids) injectedPromptMap.delete(String(id));
    },
    getVariables() {
      if (!chatMetadata.variables || typeof chatMetadata.variables !== 'object') {
        chatMetadata.variables = {};
      }
      return chatMetadata.variables;
    },
    replaceVariables(nextVars) {
      chatMetadata.variables = (nextVars && typeof nextVars === 'object') ? nextVars : {};
      persistMetadataDebounced();
    },
    getCharWorldbookNames() {
      const name = String(card.character_name || card.name || currentSessionId);
      return { primary: `${name} 世界书`, additional: [] };
    },
    async getWorldbook() {
      return worldFiles.map((w, i) => ({
        uid: i,
        name: w.title,
        enabled: true,
        strategy: { type: 'selective', keys: [w.title] },
        content: w.content,
      }));
    },
    async triggerSlash(command) {
      const cmd = String(command || '').trim();
      if (cmd.startsWith('/send ')) {
        return runGeneration({ userText: cmd.slice(6).trim(), mode: 'normal' });
      }
      if (cmd === '/trigger' || cmd.startsWith('/trigger ')) {
        return runGeneration({ userText: '', mode: 'continue' });
      }
      if (cmd === '/regenerate' || cmd === '/swipe') {
        return runGeneration({ userText: '', mode: 'swipe' });
      }
      return { ok: true };
    },
    eventOn: (name, fn) => eventSource.on(name, fn),
    eventOnce: (name, fn) => eventSource.once(name, fn),
    eventRemoveListener: (name, fn) => eventSource.removeListener(name, fn),
    eventEmit: (name, ...args) => eventSource.emit(name, ...args),
  };

  // 10. 供原生 iOS 层调用的双向同步桥（从中间 AGY 页生成完后热刷新右边 IGS 舞台 / 切换存档 / 切换模型）
  window.__NOVELAGY_IGS_BRIDGE__ = {
    setModel(modelId) {
      currentModel = String(modelId || '');
    },
    async reloadSession(sessionId) {
      const targetId = sessionId || currentSessionId;
      if (!targetId) return;
      const changed = targetId !== currentSessionId;
      currentSessionId = targetId;
      const resp = await fetch(`/api/igs/sessions/${encodeURIComponent(targetId)}`);
      if (!resp.ok) return;
      const data = await resp.json();
      const prevLen = chat.length;
      const prevLast = prevLen > 0 ? String(chat[prevLen - 1].mes || '') : '';
      card = data.card || {};
      chat = Array.isArray(data.chat) ? data.chat : [];
      chatMetadata = data.metadata || {};
      worldFiles = Array.isArray(data.world_files) ? data.world_files : [];
      syncChatDom();
      if (changed) {
        eventSource.emit(EVENT_TYPES.CHAT_CHANGED, currentSessionId);
        eventSource.emit(EVENT_TYPES.CHAT_LOADED);
      } else if (chat.length > prevLen || (chat.length > 0 && String(chat[chat.length - 1].mes || '') !== prevLast)) {
        eventSource.emit(EVENT_TYPES.MESSAGE_RECEIVED, chat.length - 1);
        eventSource.emit(EVENT_TYPES.GENERATION_ENDED);
      }
    },
    openReader() {
      if (window.IGS) {
        try {
          if (typeof window.IGS.openLatestAvailable === 'function') {
            return window.IGS.openLatestAvailable();
          }
          if (typeof window.IGS.openReader === 'function') {
            return window.IGS.openReader();
          }
        } catch (_) {}
      }
      return null;
    },
    openSettings() {
      if (window.IGS && typeof window.IGS.openSettings === 'function') {
        try { window.IGS.openSettings(); } catch (_) {}
      }
    },
  };

  // 预初始化 DOM 并自动在 IGS 就绪后拉起全屏阅读器舞台
  document.addEventListener('DOMContentLoaded', () => {
    ensureDomSkeleton();
    syncChatDom();
    setTimeout(() => {
      eventSource.emit(EVENT_TYPES.APP_READY);
      eventSource.emit(EVENT_TYPES.CHAT_CHANGED, currentSessionId);
    }, 80);

    // 轮询等待官方 igs.bundle.js 完成初始化（含其内部 3s 启动保护）后自动打开全屏阅读器
    let tries = 0;
    let openedOnce = false;
    const autoOpenTimer = setInterval(() => {
      tries += 1;
      const igs = window.IGS;
      if (igs && (typeof igs.openLatestAvailable === 'function' || typeof igs.openReader === 'function')) {
        if (!openedOnce && tries >= 16) { // 约 3.2s，避开 IGS 内部 3000ms 启动冷却期
          openedOnce = true;
          try {
            const res = typeof igs.openLatestAvailable === 'function' ? igs.openLatestAvailable() : igs.openReader();
            if (res && typeof res.then === 'function') {
              res.catch(() => {});
            }
          } catch (err) {
            console.warn('[NovelAGY IGS Shim] auto openLatestAvailable warning:', err);
          }
        }
        const hasStage = document.querySelectorAll('[class*="igs-"]').length > 10;
        if (hasStage || tries >= 22) {
          clearInterval(autoOpenTimer);
          const splash = document.getElementById('novelagy-igs-splash');
          if (splash) splash.remove();
          postNativeMessage('igs_ready', {
            version: igs.version || cfg.igsVersion || '',
            sessionId: currentSessionId,
          });
        }
      } else if (tries >= 60) {
        clearInterval(autoOpenTimer);
        const splash = document.getElementById('novelagy-igs-splash');
        if (splash) splash.remove();
      }
    }, 200);
  });
})();
