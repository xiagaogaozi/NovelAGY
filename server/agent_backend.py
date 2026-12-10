"""Antigravity 常驻 ACP（Agent Client Protocol）后端：直接驱动本机 `agy acp` 守护进程。"""
from __future__ import annotations

import asyncio, hashlib, json, os, shutil
from contextlib import suppress
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, AsyncIterator

DEFAULT_FALLBACK_MODELS: list[dict[str, str]] = [
    {"id": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"},
    {"id": "gemini-4-neon-medium", "name": "Gemini 4 Neon (Medium)"},
    {"id": "gemini-4-hydrogen-high", "name": "Gemini 4 Hydrogen (High)"},
    {"id": "claude-sonnet-5-5-high", "name": "Claude Sonnet 5.5 (High)"},
]
SUBAGENT_TOOL_KEYWORDS = ("invoke_subagent", "run_workflow", "swarm", "subagent")


@dataclass
class AgentEvent:
    """推送给前端的标准化流式事件。"""
    type: str
    data: dict[str, Any] = field(default_factory=dict)


def build_novel_prompt(
    user_text: str, project_name: str, project_dir: Path, is_first_turn: bool = False,
    excerpt_context: dict[str, Any] | None = None, attachment_paths: list[str] | None = None,
) -> str:
    """拼装发给 AGY 的提示词，自动注入小说目录规范、长按引用上下文及附件路径。"""
    parts: list[str] = []
    if is_first_turn:
        parts.append(
            f"[小说项目上下文]\n当前小说：《{project_name}》（工作目录：{project_dir}）。\n目录约定：\n"
            "- `正文/`：存放各章节 TXT 文件\n- `参考书籍与设定/`（或 `设定/`、`角色/`）：存放参考书籍、同人设定、酒馆角色卡、世界观\n"
            "- `参考文风/`：存放文风样本\n创作或改稿时请优先查阅设定与文风目录保持一致性，修改或新增章节时直接读写对应 TXT 文件。\n"
        )
    if excerpt_context:
        before, after = excerpt_context.get("context_before", ""), excerpt_context.get("context_after", "")
        parts.append(
            f"[阅读器划词改稿请求]\n目标章节：{excerpt_context.get('chapter_id', '')}\n"
            + (f"上文参考：\n{before}\n" if before else "")
            + f'选中原文：\n"""\n{excerpt_context.get("selected_text", "")}\n"""\n'
            + (f"下文参考：\n{after}\n" if after else "")
            + f"作者修改意见：{excerpt_context.get('instruction') or user_text}\n请直接定位并修改该章节文件中的对应段落，完成后简要说明改动点。"
        )
    elif user_text.strip():
        parts.append(user_text.strip())
    if attachment_paths:
        parts.append("[用户附加的本地文件/图片]\n请读取并参考以下附件：\n" + "\n".join(f"- {p}" for p in attachment_paths))
    return "\n\n".join(parts)


def build_history_recovery_prompt(base_prompt: str, project_name: str, project_dir: Path, history_messages: list[dict[str, Any]], max_messages: int = 8) -> str:
    """旧 ACP 会话失效时，注入项目上下文与最近几轮对话摘要实现无缝续聊。"""
    snippets = [
        f"{'用户' if it.get('role') == 'user' else '助手'}：{t[:600] + '...(已截断)' if len(t) > 600 else t}"
        for it in history_messages[-max_messages:]
        if (t := str(it.get("text") or "").strip()) and not t.startswith("⚠️")
    ]
    header = f"[会话自动续接上下文]\n当前小说：《{project_name}》（工作目录：{project_dir}）。\n说明：本机 Antigravity 进程曾重启导致旧会话句柄失效，以下是本对话此前最近几轮记录，请无缝承接继续完成用户的最新指令。"
    return f"{header}{('\n\n' + '\n'.join(snippets)) if snippets else ''}\n\n[用户最新指令]\n{base_prompt}"


def build_agy_subprocess_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if k.lower() not in ("http_proxy", "https_proxy", "all_proxy")}
    env.setdefault("PYTHONIOENCODING", "utf-8")
    env.update(NO_PROXY="localhost,127.0.0.1,::1", no_proxy="localhost,127.0.0.1,::1", GODEBUG="tlsmlkem=0")
    return env


def _extract_subagent_info(title: str, raw_input: dict[str, Any]) -> tuple[str, str] | None:
    if not any(kw in title.lower() for kw in SUBAGENT_TOOL_KEYWORDS) and not any(k in raw_input for k in ("Role", "role", "TypeName")):
        return None
    role = str(raw_input.get("Role") or raw_input.get("role") or raw_input.get("TypeName") or raw_input.get("name") or title).strip()
    summary = str(raw_input.get("Prompt") or raw_input.get("prompt") or raw_input.get("Description") or raw_input.get("brief") or raw_input.get("title") or "").strip()
    return role or "子代理", summary[:120]


def parse_acp_session_update(update: dict[str, Any]) -> list[AgentEvent]:
    """将 ACP `session/update` 通知转换为标准 AgentEvent。"""
    kind = str(update.get("sessionUpdate") or "").lower()
    if kind in ("agent_thought_chunk", "agent_message_chunk"):
        c = update.get("content") or {}
        text = c.get("text") if isinstance(c, dict) else str(c)
        return [AgentEvent("thought_delta" if kind == "agent_thought_chunk" else "text_delta", {"text": str(text)})] if text else []

    call_id, title = str(update.get("toolCallId") or update.get("id") or ""), str(update.get("title") or update.get("name") or update.get("kind") or "tool")
    if kind == "tool_call":
        raw_input = update.get("rawInput") or update.get("input") or {}
        if not isinstance(raw_input, dict):
            raw_input = {"value": str(raw_input)}
        events = [AgentEvent("subagent_update", {"id": call_id, "role": sub[0], "summary": sub[1], "status": "running"})] if (sub := _extract_subagent_info(title, raw_input)) else []
        return events + [AgentEvent("tool_call", {"id": call_id, "name": title, "args": raw_input})]
    if kind == "tool_call_update" and (st := str(update.get("status") or "").lower()) in ("completed", "failed", "error"):
        ok = st == "completed"
        return [AgentEvent("tool_result", {"id": call_id, "name": title, "ok": ok}), AgentEvent("subagent_update", {"id": call_id, "status": "completed" if ok else "failed"})]
    return []


class AgyAcpBackend:
    """常驻 `agy acp` 守护进程驱动：零冷启动、账号切换热重载、多会话并发流式输出。"""

    def __init__(self, agy_bin: str = "agy", default_cwd: Path | None = None) -> None:
        self.agy_bin, self.default_cwd = agy_bin, default_cwd or Path.cwd()
        self._proc: asyncio.subprocess.Process | None = None
        self._reader_task: asyncio.Task[None] | None = None
        self._write_lock, self._start_lock, self._next_id = asyncio.Lock(), asyncio.Lock(), 1
        self._pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self._session_queues: dict[str, asyncio.Queue[AgentEvent | None]] = {}
        self._local_to_acp_session: dict[str, str] = {}
        self._cached_models: list[dict[str, str]] = []
        self._default_model = "gemini-4-neon-high"
        self._oauth_token_path = Path(os.environ.get("NOVELAGY_AGY_OAUTH_FILE", str(Path.home() / ".gemini/antigravity-cli/antigravity-oauth-token")))
        self._agm_data_dir = Path(os.environ.get("NOVELAGY_AGM_DATA_DIR", str(Path.home() / ".local/antigravity-server/data")))
        self._last_agm_account_id = self._read_agm_current_account_id()
        self._active_account_fingerprint: tuple[str, str] | None = None

    def _read_agm_current_account_id(self) -> str | None:
        with suppress(Exception):
            idx = self._agm_data_dir / "accounts.json"
            if idx.is_file():
                return str(json.loads(idx.read_text(encoding="utf-8")).get("current_account_id") or "").strip() or None
        return None

    def _sync_from_agm_if_changed(self) -> bool:
        """监测 Antigravity-Manager 切号并自动同步至 agy-cli 凭证文件。"""
        cid = self._read_agm_current_account_id()
        if not cid:
            return False
        if self._last_agm_account_id is None:
            self._last_agm_account_id = cid
            return False
        if cid == self._last_agm_account_id or not (acc_file := self._agm_data_dir / "accounts" / f"{cid}.json").is_file():
            return False
        with suppress(Exception):
            acc = json.loads(acc_file.read_text(encoding="utf-8"))
            tok = acc.get("token") if isinstance(acc.get("token"), dict) else {}
            access, refresh = str(tok.get("access_token") or "").strip(), str(tok.get("refresh_token") or "").strip()
            if not (access or refresh):
                return False
            auth_method = "consumer"
            with suppress(Exception):
                if self._oauth_token_path.is_file():
                    auth_method = str(json.loads(self._oauth_token_path.read_text(encoding="utf-8")).get("auth_method") or "consumer")
            exp_ts = tok.get("expiry_timestamp")
            dt = datetime.fromtimestamp(float(exp_ts), tz=timezone.utc) if isinstance(exp_ts, (int, float)) and exp_ts > 0 else datetime.now(timezone.utc)
            payload = {
                "token": {"access_token": access, "token_type": str(tok.get("token_type") or "Bearer"), "refresh_token": refresh, "expiry": dt.isoformat().replace("+00:00", "Z"), "expires_in": int(tok.get("expires_in") or 3599)},
                "auth_method": auth_method, "id_token_email": str(acc.get("email") or tok.get("email") or ""),
            }
            self._oauth_token_path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self._oauth_token_path.with_suffix(".tmp")
            tmp.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
            if os.name != "nt":
                os.chmod(tmp, 0o600)
            tmp.replace(self._oauth_token_path)
            self._last_agm_account_id = cid
            return True
        return False

    def _read_account_fingerprint(self) -> tuple[str, str] | None:
        with suppress(Exception):
            if self._oauth_token_path.is_file():
                data = json.loads(self._oauth_token_path.read_text(encoding="utf-8"))
                rt = str((data.get("token") or {}).get("refresh_token") or "").strip()
                return str(data.get("id_token_email") or "").strip().lower(), (hashlib.sha256(rt.encode()).hexdigest()[:16] if rt else "")
        return None

    async def start(self) -> None:
        async with self._start_lock:
            self._sync_from_agm_if_changed()
            cur_fp = self._read_account_fingerprint()
            switched = self._active_account_fingerprint is not None and cur_fp is not None and cur_fp != self._active_account_fingerprint and not self._session_queues
            alive = self._proc is not None and self._proc.returncode is None and self._reader_task is not None and not self._reader_task.done()
            if alive and not switched:
                return
            if switched:
                self._cached_models.clear()
            if self._proc is not None or self._reader_task is not None:
                await self.stop()
            self._local_to_acp_session.clear()
            self._active_account_fingerprint = cur_fp
            cmd = [shutil.which(self.agy_bin) or self.agy_bin, "acp", "--dangerously-skip-permissions", "--include-default-customizations=false", "--disable-telemetry"]
            self._proc = await asyncio.create_subprocess_exec(
                *cmd, cwd=str(self.default_cwd if self.default_cwd.exists() else Path.cwd()),
                stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
                limit=64 * 1024 * 1024, env=build_agy_subprocess_env(),
            )
            self._reader_task = asyncio.create_task(self._read_loop())
            await self._rpc("initialize", {"protocolVersion": 1, "clientCapabilities": {}}, timeout=30.0)

    async def stop(self) -> None:
        if self._reader_task:
            self._reader_task.cancel()
            self._reader_task = None
        if self._proc and self._proc.returncode is None:
            self._proc.terminate()
            try:
                await asyncio.wait_for(self._proc.wait(), timeout=3.0)
            except asyncio.TimeoutError:
                self._proc.kill()
        self._proc = None

    async def _send_raw(self, payload: dict[str, Any]) -> None:
        assert self._proc is not None and self._proc.stdin is not None
        line = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
        async with self._write_lock:
            self._proc.stdin.write(line)
            await self._proc.stdin.drain()

    async def _rpc(self, method: str, params: dict[str, Any], timeout: float = 60.0) -> dict[str, Any]:
        req_id, self._next_id = self._next_id, self._next_id + 1
        fut: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
        self._pending[req_id] = fut
        await self._send_raw({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
        try:
            resp = await asyncio.wait_for(fut, timeout=timeout)
        finally:
            self._pending.pop(req_id, None)
        if err := resp.get("error"):
            raise RuntimeError((err.get("message") if isinstance(err, dict) else str(err)) or f"ACP RPC {method} 失败")
        return resp.get("result") or {}

    async def _read_loop(self) -> None:
        proc = self._proc
        assert proc is not None and proc.stdout is not None
        exit_reason = "Antigravity ACP 进程已退出"
        try:
            while True:
                try:
                    raw = await proc.stdout.readline()
                except ValueError:
                    continue
                if not raw:
                    break
                try:
                    obj = json.loads(raw.decode("utf-8", errors="replace").strip())
                except json.JSONDecodeError:
                    continue
                if not isinstance(obj, dict):
                    continue
                if "id" in obj and (fut := self._pending.get(obj["id"])) and not fut.done():
                    fut.set_result(obj)
                elif obj.get("method") == "session/update":
                    params = obj.get("params") or {}
                    if q := self._session_queues.get(str(params.get("sessionId") or "")):
                        for ev in parse_acp_session_update(params.get("update") or {}):
                            await q.put(ev)
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            exit_reason = f"Antigravity ACP 通信异常: {exc!r}"
        finally:
            if self._proc is proc:
                if proc.returncode is None:
                    with suppress(Exception):
                        proc.terminate()
                self._proc = None
                self._local_to_acp_session.clear()
            for fut in list(self._pending.values()):
                if not fut.done():
                    fut.set_exception(RuntimeError(exit_reason))
            for q in list(self._session_queues.values()):
                await q.put(None)

    def _update_models_cache(self, res: dict[str, Any]) -> None:
        mb = res.get("models") or {}
        if parsed := [{"id": mid, "name": str(it.get("name") or mid).strip()} for it in (mb.get("availableModels") or []) if isinstance(it, dict) and (mid := str(it.get("modelId") or "").strip())]:
            self._cached_models = parsed
        if cur := str(mb.get("currentModelId") or "").strip():
            self._default_model = cur

    async def list_models(self, force_refresh: bool = False) -> list[dict[str, str]]:
        if not force_refresh and self._cached_models:
            return self._cached_models
        with suppress(Exception):
            await self.start()
            cwd = self.default_cwd if self.default_cwd.exists() else Path.cwd()
            self._update_models_cache(await self._rpc("session/new", {"cwd": str(cwd), "mcpServers": []}, timeout=45.0))
        return self._cached_models or DEFAULT_FALLBACK_MODELS

    async def cancel(self, local_conv_id: str) -> bool:
        if (sid := self._local_to_acp_session.get(local_conv_id)) and self._proc and self._proc.returncode is None:
            with suppress(Exception):
                await self._send_raw({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": sid}})
                return True
        return False

    async def _load_or_create_session(self, local_conv_id: str, cwd: Path, target_sid: str | None) -> tuple[str, bool]:
        if target_sid:
            with suppress(Exception):
                res = await self._rpc("session/load", {"sessionId": target_sid, "cwd": str(cwd), "mcpServers": []}, timeout=30.0)
                self._update_models_cache(res)
                loaded = str(res.get("sessionId") or target_sid)
                self._local_to_acp_session[local_conv_id] = loaded
                return loaded, False
        res = await self._rpc("session/new", {"cwd": str(cwd), "mcpServers": []}, timeout=45.0)
        self._update_models_cache(res)
        if not (sid := str(res.get("sessionId") or "")):
            raise RuntimeError("ACP session/new 未返回 sessionId")
        self._local_to_acp_session[local_conv_id] = sid
        with suppress(Exception):
            await self._rpc("session/set_mode", {"sessionId": sid, "modeId": "accept-edits"}, timeout=10.0)
        return sid, bool(target_sid)

    async def stream_chat(
        self, local_conv_id: str, prompt: str, cwd: Path, agy_conversation_id: str | None = None,
        model: str = "gemini-4-neon-high", effort: str = "medium", recovery_prompt: str | None = None,
    ) -> AsyncIterator[AgentEvent]:
        del effort
        is_nf = lambda e: "session not found" in str(e).lower()
        try:
            await self.start()
            existing = self._local_to_acp_session.get(local_conv_id)
            sid, recreated = (existing, False) if existing else await self._load_or_create_session(local_conv_id, cwd, agy_conversation_id)
        except Exception as exc:
            yield AgentEvent("error", {"message": f"启动本机 Antigravity 失败：{exc}"})
            return

        effective_prompt = recovery_prompt if (recreated and recovery_prompt) else prompt
        for attempt in range(2):
            need_recover = False
            if model:
                try:
                    await self._rpc("session/set_model", {"sessionId": sid, "modelId": model}, timeout=15.0)
                except Exception as exc:
                    if attempt == 0 and is_nf(exc):
                        need_recover = True
                    elif is_nf(exc):
                        yield AgentEvent("error", {"message": str(exc)})
                        return

            if not need_recover:
                q: asyncio.Queue[AgentEvent | None] = asyncio.Queue()
                self._session_queues[sid] = q
                task = asyncio.create_task(self._rpc("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": effective_prompt}]}, timeout=1800.0))
                task.add_done_callback(lambda _t, qq=q: qq.put_nowait(None))
                emitted = False
                try:
                    while (ev := await q.get()) is not None:
                        emitted = True
                        yield ev
                    try:
                        res = await task
                        yield AgentEvent("done", {"agy_conversation_id": sid, "response": "", "usage": res.get("usage", {})})
                        return
                    except Exception as exc:
                        if attempt == 0 and not emitted and is_nf(exc):
                            need_recover = True
                        else:
                            err = {"message": str(exc)}
                            if is_nf(exc):
                                self._local_to_acp_session.pop(local_conv_id, None)
                            else:
                                err["agy_conversation_id"] = sid
                            yield AgentEvent("error", err)
                            return
                finally:
                    self._session_queues.pop(sid, None)
                    if not task.done():
                        task.cancel()

            if need_recover:
                self._local_to_acp_session.pop(local_conv_id, None)
                try:
                    sid, newly = await self._load_or_create_session(local_conv_id, cwd, agy_conversation_id or sid)
                    if newly and recovery_prompt:
                        effective_prompt = recovery_prompt
                except Exception as c_exc:
                    yield AgentEvent("error", {"message": f"恢复 Antigravity 会话失败：{c_exc}"})
                    return
