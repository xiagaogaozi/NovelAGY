/**
 * NovelAGY 虚拟酒馆宿主壳（IGS Host Shim）
 * 零修改兼容作者原版 igs.bundle.js：注入 SillyTavern / TavernHelper / 隐藏 DOM / 反代鉴权拦截与 ACP 流式同步。
 */
(function initNovelAgyIgsHostShim() {
  'use strict';

  const cfg = window.__NOVELAGY_IGS_BOOT__ || {};
  const BASE = String(cfg.basePrefix || '').replace(/\/+$/, '');
  const TOKEN = String(cfg.token || '');
  let currentSessionId = String(cfg.sessionId || '');
  let currentModel = String(cfg.model || '');

  // 1. 透明反代前缀改写（兼容带/不带前导斜杠的相对路径与 <img src>）与 Bearer 鉴权头注入
  const REWRITE_PREFIXES = ['/api/', '/user/', '/proxy/', '/igs-dist/', '/igs-host/', '/characters/'];
  const REL_PREFIXES = ['api/', 'user/', 'proxy/', 'characters/'];
  const rewriteUrl = (u) => {
    if (typeof u !== 'string') return u;
    if (REL_PREFIXES.some((p) => u.startsWith(p))) return (BASE ? BASE + '/' : '/') + u;
    return (BASE && REWRITE_PREFIXES.some((p) => u.startsWith(p))) ? BASE + u : u;
  };
  const imgSrcDesc = Object.getOwnPropertyDescriptor(HTMLImageElement.prototype, 'src');
  if (imgSrcDesc?.set) {
    Object.defineProperty(HTMLImageElement.prototype, 'src', { ...imgSrcDesc, set(v) { imgSrcDesc.set.call(this, rewriteUrl(v)); } });
  }
  const origSetAttr = Element.prototype.setAttribute;
  Element.prototype.setAttribute = function (k, v) {
    return origSetAttr.call(this, k, (k === 'src' || k === 'href') && typeof v === 'string' ? rewriteUrl(v) : v);
  };
  const isOurBackend = (u) => {
    if (typeof u !== 'string') return false;
    if (u.startsWith('/') && !u.startsWith('//')) return true;
    try { return new URL(u, location.origin).origin === location.origin; } catch { return false; }
  };

  const origFetch = window.fetch.bind(window);
  window.fetch = function patchedFetch(input, init) {
    let target = input, nextInit = init ? { ...init } : {};
    if (typeof input === 'string') target = rewriteUrl(input);
    else if (input && typeof input.url === 'string') {
      const u = new URL(input.url, location.origin);
      if (u.origin === location.origin && BASE && REWRITE_PREFIXES.some((p) => u.pathname.startsWith(p))) {
        target = new Request(u.origin + BASE + u.pathname + u.search + u.hash, input);
      }
    }
    const urlStr = typeof target === 'string' ? target : (target?.url || '');
    if (TOKEN && isOurBackend(urlStr)) {
      const h = new Headers(nextInit.headers || target?.headers || undefined);
      if (!h.has('Authorization')) h.set('Authorization', 'Bearer ' + TOKEN);
      nextInit.headers = h;
      if (!nextInit.credentials) nextInit.credentials = 'same-origin';
    }
    return origFetch(target, nextInit);
  };

  const origXhrOpen = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (m, url, ...rest) {
    this.__novelagyUrl = typeof url === 'string' ? rewriteUrl(url) : url;
    return origXhrOpen.call(this, m, this.__novelagyUrl, ...rest);
  };
  const origXhrSend = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.send = function (body) {
    try { if (TOKEN && isOurBackend(this.__novelagyUrl)) this.setRequestHeader('Authorization', 'Bearer ' + TOKEN); } catch (_) {}
    return origXhrSend.call(this, body);
  };

  // 2. SillyTavern 兼容事件总线
  const EVENT_TYPES = Object.freeze({
    APP_READY: 'app_ready', CHAT_CHANGED: 'chat_id_changed', CHAT_LOADED: 'chatLoaded',
    GENERATION_STARTED: 'generation_started', GENERATION_STOPPED: 'generation_stopped', GENERATION_ENDED: 'generation_ended',
    GENERATION_AFTER_COMMANDS: 'GENERATION_AFTER_COMMANDS', CHAT_COMPLETION_PROMPT_READY: 'chat_completion_prompt_ready',
    MESSAGE_SENT: 'message_sent', MESSAGE_RECEIVED: 'message_received', MESSAGE_UPDATED: 'message_updated',
    MESSAGE_EDITED: 'message_edited', MESSAGE_DELETED: 'message_deleted', MESSAGE_SWIPED: 'message_swiped',
    WORLDINFO_ENTRIES_LOADED: 'worldinfo_entries_loaded', STREAM_TOKEN_RECEIVED: 'stream_token_received',
  });
  const listeners = new Map();
  const eventSource = {
    on(n, fn) { if (typeof fn === 'function') { if (!listeners.has(n)) listeners.set(n, new Set()); listeners.get(n).add(fn); } return eventSource; },
    once(n, fn) { if (typeof fn !== 'function') return eventSource; const w = (...a) => { eventSource.removeListener(n, w); return fn(...a); }; return eventSource.on(n, w); },
    removeListener(n, fn) { listeners.get(n)?.delete(fn); return eventSource; },
    off(n, fn) { return eventSource.removeListener(n, fn); },
    emit(n, ...a) { for (const fn of [...(listeners.get(n) || [])]) { try { fn(...a); } catch (e) { console.warn('[IGS Shim]', n, e); } } },
  };

  // 3. 状态与隐藏标准酒馆 DOM
  let chat = Array.isArray(cfg.initialChat) ? cfg.initialChat : [];
  let chatMetadata = (cfg.initialMetadata && typeof cfg.initialMetadata === 'object') ? cfg.initialMetadata : {};
  let card = (cfg.initialCard && typeof cfg.initialCard === 'object') ? cfg.initialCard : {};
  let worldFiles = Array.isArray(cfg.initialWorldFiles) ? cfg.initialWorldFiles : [];
  const extensionPrompts = {}, injectedPromptMap = new Map();
  let isGenerating = false, activeAbort = null, saveMetaTimer = null;

  const esc = (s) => String(s || '').replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
  const makeMsg = (name, isUser, mes) => ({ name, is_user: isUser, is_system: false, send_date: Date.now(), mes, swipe_id: 0, swipes: [mes], swipe_info: [{}], extra: {} });
  const postNative = (type, payload) => { try { window.webkit?.messageHandlers?.novelagyIgs?.postMessage({ type, ...(payload || {}) }); } catch (_) {} };

  function ensureDom() {
    let root = document.getElementById('novelagy-st-dom');
    if (root) return root;
    root = document.createElement('div');
    root.id = 'novelagy-st-dom';
    root.style.cssText = 'position:fixed;left:-99999px;top:0;width:1px;height:1px;overflow:hidden;pointer-events:none;';
    root.innerHTML = '<div id="chat"></div><textarea id="send_textarea"></textarea><button id="send_but" type="button"></button><button id="mes_stop" type="button"></button><div id="extensions_settings2"></div><div id="extensionsMenu"></div>';
    document.body.appendChild(root);
    const ta = root.querySelector('#send_textarea');
    root.querySelector('#send_but').addEventListener('click', () => { const t = String(ta.value || '').trim(); if (t) { ta.value = ''; runGeneration({ userText: t, mode: 'normal' }); } });
    root.querySelector('#mes_stop').addEventListener('click', () => abortGeneration());
    return root;
  }

  function syncChatDom() {
    const chatEl = ensureDom().querySelector('#chat');
    if (!chatEl) return;
    chatEl.innerHTML = chat.map((m, i) => `<div class="mes" mesid="${i}" is_user="${m.is_user ? 'true' : 'false'}" is_system="${m.is_system ? 'true' : 'false'}" ch_name="${esc(m.name)}"><div class="mes_block"><div class="name_text">${esc(m.name)}</div><div class="mes_text">${esc(m.mes)}</div></div></div>`).join('');
  }
  function updateMsgDom(idx) {
    const el = ensureDom().querySelector(`.mes[mesid="${idx}"] .mes_text`);
    if (!el || !chat[idx]) return syncChatDom();
    el.textContent = String(chat[idx].mes || '');
  }

  // 4. 后端持久化与 ACP 生成流
  const apiPut = (sub, body) => currentSessionId ? fetch(`/api/igs/sessions/${encodeURIComponent(currentSessionId)}/${sub}`, { method: 'PUT', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) }).catch(() => {}) : Promise.resolve();
  const persistChat = () => { syncChatDom(); return apiPut('chat', { chat }); };
  const persistMeta = () => apiPut('metadata', { metadata: chatMetadata });
  const persistMetaDebounced = () => { clearTimeout(saveMetaTimer); saveMetaTimer = setTimeout(persistMeta, 350); };

  async function abortGeneration() {
    try { activeAbort?.abort(); } catch (_) {}
    activeAbort = null;
    if (currentSessionId) fetch(`/api/igs/sessions/${encodeURIComponent(currentSessionId)}/abort`, { method: 'POST' }).catch(() => {});
    if (isGenerating) { isGenerating = false; eventSource.emit(EVENT_TYPES.GENERATION_STOPPED); eventSource.emit(EVENT_TYPES.GENERATION_ENDED); }
  }

  async function runGeneration({ userText = '', mode = 'normal' } = {}) {
    if (!currentSessionId || isGenerating) return { ok: false, reason: !currentSessionId ? 'no-session' : 'already-generating' };
    const charName = String(card.character_name || card.name || currentSessionId), userName = String(card.user_name || 'User');
    if (mode === 'normal' && userText) {
      chat.push(makeMsg(userName, true, userText));
      await persistChat();
      eventSource.emit(EVENT_TYPES.MESSAGE_SENT, chat.length - 1);
    }

    isGenerating = true; activeAbort = new AbortController();
    eventSource.emit(EVENT_TYPES.GENERATION_STARTED, mode, {}, false);
    postNative('generation_state', { running: true, sessionId: currentSessionId });
    const promptPayload = { chat: chat.slice(-12).map((m) => ({ role: m.is_user ? 'user' : 'assistant', content: String(m.mes || '') })), dryRun: false };
    eventSource.emit(EVENT_TYPES.CHAT_COMPLETION_PROMPT_READY, promptPayload);

    const isSwipe = (mode === 'swipe' || mode === 'regenerate') && chat.length > 0 && !chat[chat.length - 1].is_user;
    let targetIdx = chat.length - 1;
    if (isSwipe) {
      const m = chat[targetIdx]; if (!Array.isArray(m.swipes)) m.swipes = [String(m.mes || '')];
      m.swipes.push(''); m.swipe_id = m.swipes.length - 1; m.mes = '';
    } else {
      chat.push(makeMsg(charName, false, '')); targetIdx = chat.length - 1;
    }
    syncChatDom();

    let acc = '';
    try {
      const injected = [
        ...Object.entries(extensionPrompts).filter(([, v]) => v?.value?.trim()).map(([id, v]) => ({ id, position: v.position || 0, depth: v.depth || 0, content: v.value.trim() })),
        ...[...injectedPromptMap.entries()].filter(([, v]) => v?.content?.trim()).map(([id, v]) => ({ id, position: v.position || 'in_chat', depth: v.depth || 0, content: v.content.trim() })),
      ];
      const extraSystem = promptPayload.chat.filter((x) => x.role === 'system' && x.content).map((x) => x.content);
      const resp = await fetch(`/api/igs/sessions/${encodeURIComponent(currentSessionId)}/generate`, {
        method: 'POST', headers: { 'Content-Type': 'application/json' }, signal: activeAbort.signal,
        body: JSON.stringify({ user_text: userText, mode, model: currentModel, injected_prompts: injected, extra_system: extraSystem }),
      });
      if (!resp.ok || !resp.body) throw new Error((await resp.text().catch(() => `HTTP ${resp.status}`)).slice(0, 240));
      const reader = resp.body.getReader(), dec = new TextDecoder('utf-8');
      let buf = '';
      while (true) {
        const { value, done } = await reader.read(); if (done) break;
        buf += dec.decode(value, { stream: true });
        const parts = buf.split('\n\n'); buf = parts.pop() || '';
        for (const chunk of parts) {
          const line = chunk.split('\n').find((l) => l.startsWith('data:')); if (!line) continue;
          let ev; try { ev = JSON.parse(line.slice(5).trim()); } catch { continue; }
          if (ev.type === 'text_delta' && ev.text) {
            acc += ev.text; chat[targetIdx].mes = chat[targetIdx].swipes[chat[targetIdx].swipe_id] = acc;
            updateMsgDom(targetIdx); eventSource.emit(EVENT_TYPES.STREAM_TOKEN_RECEIVED, acc);
          } else if (ev.type === 'done' && ev.final_text) {
            acc = ev.final_text; chat[targetIdx].mes = chat[targetIdx].swipes[chat[targetIdx].swipe_id] = acc;
          } else if (ev.type === 'error') throw new Error(ev.message || 'AGY 生成失败');
        }
      }
      await persistChat();
      if (isSwipe) eventSource.emit(EVENT_TYPES.MESSAGE_SWIPED, targetIdx);
      eventSource.emit(EVENT_TYPES.MESSAGE_RECEIVED, targetIdx);
      return { ok: true, messageId: targetIdx };
    } catch (err) {
      if (err?.name === 'AbortError') { eventSource.emit(EVENT_TYPES.GENERATION_STOPPED); return { ok: false, reason: 'aborted' }; }
      const errMsg = `⚠️ 生成失败：${err?.message || err}`;
      if (!acc) { chat[targetIdx].mes = chat[targetIdx].swipes[chat[targetIdx].swipe_id] = errMsg; await persistChat(); }
      window.toastr?.error?.(errMsg, 'NovelAGY');
      return { ok: false, reason: String(err?.message || err) };
    } finally {
      isGenerating = false; activeAbort = null; eventSource.emit(EVENT_TYPES.GENERATION_ENDED);
      postNative('generation_state', { running: false, sessionId: currentSessionId });
    }
  }

  // 5. SillyTavern.getContext() 与 TavernHelper 兼容 API
  const powerUserSettings = { persona_description: '', persona_description_position: 0 };
  const buildChar = () => {
    const name = String(card.character_name || card.name || currentSessionId || 'Character');
    const base = { name, description: String(card.description || ''), personality: String(card.personality || ''), scenario: String(card.scenario || ''), first_mes: String(card.first_mes || '') };
    return { ...base, avatar: `${currentSessionId || 'default'}.png`, data: { ...base, system_prompt: String(card.system_prompt || ''), character_book: { name: `${name} 世界书`, entries: worldFiles.map((w, i) => ({ uid: i, key: [w.title], comment: w.title, content: w.content, enabled: true })) } } };
  };
  const contextObj = {
    get chat() { return chat; }, set chat(v) { if (Array.isArray(v)) { chat = v; syncChatDom(); } },
    get chatMetadata() { return chatMetadata; }, set chatMetadata(v) { if (v && typeof v === 'object') chatMetadata = v; },
    get chatId() { return currentSessionId; }, get name1() { return String(card.user_name || 'User'); },
    get name2() { return String(card.character_name || card.name || currentSessionId || 'Character'); },
    get characters() { return [buildChar()]; }, characterId: 0, groupId: null,
    eventSource, eventTypes: EVENT_TYPES, event_types: EVENT_TYPES, extensionPrompts, powerUserSettings,
    getCurrentChatId: () => currentSessionId || null,
    getRequestHeaders: () => ({ 'Content-Type': 'application/json', ...(TOKEN ? { Authorization: 'Bearer ' + TOKEN } : {}) }),
    saveChat: persistChat, saveMetadata: persistMeta, saveMetadataDebounced: persistMetaDebounced, updateMessageBlock: updateMsgDom,
    setExtensionPrompt(k, v, position = 1, depth = 0, scan = false, role = 0) { if (!v) delete extensionPrompts[k]; else extensionPrompts[k] = { value: String(v), position, depth, scan, role }; },
    async generateRaw({ prompt = '', systemPrompt = '' } = {}) {
      const r = await fetch('/api/backends/chat-completions/generate', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ chat_completion_source: 'custom', custom_url: 'novelagy://acp', messages: [...(systemPrompt ? [{ role: 'system', content: systemPrompt }] : []), { role: 'user', content: String(prompt || '') }] }) });
      return (await r.json())?.choices?.[0]?.message?.content || '';
    },
    generateQuietPrompt: (p) => contextObj.generateRaw({ prompt: p }),
    stopGeneration: abortGeneration,
  };
  window.SillyTavern = { getContext: () => contextObj };
  window.eventSource = eventSource; window.event_types = EVENT_TYPES; window.power_user = powerUserSettings;

  if (!window.toastr) {
    const toast = (m, t, bg) => { const d = document.createElement('div'); d.style.cssText = `position:fixed;top:16px;right:16px;z-index:2147483647;max-width:320px;padding:10px 14px;border-radius:10px;background:${bg};color:#fff;font:13px/1.4 -apple-system,sans-serif;box-shadow:0 8px 24px rgba(0,0,0,.35);`; d.textContent = t ? `[${t}] ${m}` : String(m); document.body.appendChild(d); setTimeout(() => d.remove(), 3500); };
    window.toastr = { info: (m, t) => toast(m, t, 'rgba(37,99,235,.92)'), success: (m, t) => toast(m, t, 'rgba(22,163,74,.92)'), warning: (m, t) => toast(m, t, 'rgba(217,119,6,.92)'), error: (m, t) => toast(m, t, 'rgba(220,38,38,.92)') };
  }

  window.TavernHelper = {
    getLastMessageId: () => Math.max(0, chat.length - 1),
    getChatMessages(range = '0-{{last_message_id}}', options = {}) {
      const total = chat.length; if (!total) return [];
      const last = total - 1, resIdx = (v) => { const n = parseInt(String(v).trim(), 10); return Number.isNaN(n) ? 0 : (n < 0 ? Math.max(0, total + n) : Math.min(last, n)); };
      let start = 0, end = last;
      if (typeof range === 'number') start = end = resIdx(range);
      else {
        const spec = String(range).replace(/\{\{last_message_id\}\}/g, String(last)).trim(), m = spec.match(/^(-?\d+)\s*-\s*(-?\d+)$/);
        if (m) { start = resIdx(m[1]); end = resIdx(m[2]); if (start > end) [start, end] = [end, start]; }
        else if (/^-?\d+$/.test(spec)) start = end = resIdx(spec);
      }
      const hide = String(options?.hide_state || 'all').toLowerCase(), rf = String(options?.role || 'all').toLowerCase(), out = [];
      for (let i = start; i <= end && i < total; i++) {
        const m = chat[i], isHidden = Boolean(m.is_system), role = m.is_user ? 'user' : (isHidden ? 'system' : 'assistant');
        if ((hide === 'hidden' && !isHidden) || (hide === 'unhidden' && isHidden) || (rf !== 'all' && role !== rf)) continue;
        out.push({ message_id: i, name: m.name || '', role, is_hidden: isHidden, message: String(m.mes || ''), swipe_id: Number(m.swipe_id || 0), swipes: Array.isArray(m.swipes) ? [...m.swipes] : [String(m.mes || '')], data: m.extra || {} });
      }
      return out;
    },
    async setChatMessages(updates) {
      if (!Array.isArray(updates)) return;
      for (const it of updates) {
        const idx = Number(it.message_id); if (!Number.isInteger(idx) || idx < 0 || idx >= chat.length) continue;
        if (typeof it.message === 'string') { chat[idx].mes = it.message; const si = Number(chat[idx].swipe_id || 0); if (Array.isArray(chat[idx].swipes) && si >= 0 && si < chat[idx].swipes.length) chat[idx].swipes[si] = it.message; }
        if (it.data && typeof it.data === 'object') chat[idx].extra = { ...(chat[idx].extra || {}), ...it.data };
        updateMsgDom(idx); eventSource.emit(EVENT_TYPES.MESSAGE_EDITED, idx);
      }
      await persistChat();
    },
    injectPrompts: (ps) => Array.isArray(ps) && ps.forEach((p) => p?.id && injectedPromptMap.set(String(p.id), p)),
    uninjectPrompts: (ids) => Array.isArray(ids) && ids.forEach((id) => injectedPromptMap.delete(String(id))),
    getVariables: () => (chatMetadata.variables && typeof chatMetadata.variables === 'object' ? chatMetadata.variables : (chatMetadata.variables = {})),
    replaceVariables: (v) => { chatMetadata.variables = (v && typeof v === 'object') ? v : {}; persistMetaDebounced(); },
    getCharWorldbookNames: () => ({ primary: `${String(card.character_name || card.name || currentSessionId)} 世界书`, additional: [] }),
    getWorldbook: async () => worldFiles.map((w, i) => ({ uid: i, name: w.title, enabled: true, strategy: { type: 'selective', keys: [w.title] }, content: w.content })),
    async triggerSlash(command) {
      const cmd = String(command || '').trim();
      if (cmd.startsWith('/send ')) return runGeneration({ userText: cmd.slice(6).trim(), mode: 'normal' });
      if (cmd === '/trigger' || cmd.startsWith('/trigger ')) return runGeneration({ userText: '', mode: 'continue' });
      if (cmd === '/regenerate' || cmd === '/swipe') return runGeneration({ userText: '', mode: 'swipe' });
      return { ok: true };
    },
    eventOn: (n, f) => eventSource.on(n, f), eventOnce: (n, f) => eventSource.once(n, f),
    eventRemoveListener: (n, f) => eventSource.removeListener(n, f), eventEmit: (n, ...a) => eventSource.emit(n, ...a),
  };

  // 6. iOS 原生双向桥与自动拉起舞台
  window.__NOVELAGY_IGS_BRIDGE__ = {
    setModel: (m) => { currentModel = String(m || ''); },
    async reloadSession(sessionId) {
      const tid = sessionId || currentSessionId; if (!tid) return;
      const changed = tid !== currentSessionId; currentSessionId = tid;
      const r = await fetch(`/api/igs/sessions/${encodeURIComponent(tid)}`); if (!r.ok) return;
      const d = await r.json(), prevLen = chat.length, prevLast = prevLen ? String(chat[prevLen - 1].mes || '') : '';
      card = d.card || {}; chat = Array.isArray(d.chat) ? d.chat : []; chatMetadata = d.metadata || {}; worldFiles = Array.isArray(d.world_files) ? d.world_files : [];
      syncChatDom();
      if (changed) { eventSource.emit(EVENT_TYPES.CHAT_CHANGED, currentSessionId); eventSource.emit(EVENT_TYPES.CHAT_LOADED); }
      else if (chat.length > prevLen || (chat.length && String(chat[chat.length - 1].mes || '') !== prevLast)) { eventSource.emit(EVENT_TYPES.MESSAGE_RECEIVED, chat.length - 1); eventSource.emit(EVENT_TYPES.GENERATION_ENDED); }
    },
    openReader: () => { try { return window.IGS?.openLatestAvailable?.() ?? window.IGS?.openReader?.() ?? null; } catch { return null; } },
    openSettings: () => { try { window.IGS?.openSettings?.(); } catch (_) {} },
  };

  document.addEventListener('DOMContentLoaded', () => {
    ensureDom(); syncChatDom();
    setTimeout(() => { eventSource.emit(EVENT_TYPES.APP_READY); eventSource.emit(EVENT_TYPES.CHAT_CHANGED, currentSessionId); }, 80);
    let tries = 0, opened = false;
    const timer = setInterval(() => {
      tries += 1; const igs = window.IGS;
      if (igs && (typeof igs.openLatestAvailable === 'function' || typeof igs.openReader === 'function')) {
        if (!opened && tries >= 16) { opened = true; try { Promise.resolve(igs.openLatestAvailable ? igs.openLatestAvailable() : igs.openReader()).catch(() => {}); } catch (_) {} }
        if (document.querySelectorAll('[class*="igs-"]').length > 10 || tries >= 22) {
          clearInterval(timer); document.getElementById('novelagy-igs-splash')?.remove();
          postNative('igs_ready', { version: igs.version || cfg.igsVersion || '', sessionId: currentSessionId });
        }
      } else if (tries >= 60) { clearInterval(timer); document.getElementById('novelagy-igs-splash')?.remove(); }
    }, 200);
  });
})();
