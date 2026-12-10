"""Antigravity 常驻 ACP（Agent Client Protocol）后端：直接驱动本机 `agy acp` 守护进程。"""

from __future__ import annotations

import asyncio
import hashlib
import json
import os
import shutil
import time
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, AsyncIterator


@dataclass
class AgentEvent:
    """推送给前端的标准化流式事件。"""

    type: str  # thought_delta | text_delta | tool_call | tool_result | done | error
    data: dict[str, Any] = field(default_factory=dict)


DEFAULT_FALLBACK_MODELS: list[dict[str, str]] = [
    {"id": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"},
    {"id": "gemini-4-neon-medium", "name": "Gemini 4 Neon (Medium)"},
    {"id": "gemini-4-hydrogen-high", "name": "Gemini 4 Hydrogen (High)"},
    {"id": "claude-sonnet-5-5-high", "name": "Claude Sonnet 5.5 (High)"},
]


def build_novel_prompt(
    user_text: str,
    project_name: str,
    project_dir: Path,
    is_first_turn: bool = False,
    excerpt_context: dict[str, Any] | None = None,
    attachment_paths: list[str] | None = None,
) -> str:
    """拼装发给 AGY 的提示词，自动注入小说目录规范、长按引用上下文及附件路径。"""
    parts: list[str] = []

    if is_first_turn:
        parts.append(
            f"[小说项目上下文]\n"
            f"当前小说：《{project_name}》（工作目录：{project_dir}）。\n"
            f"目录约定：\n"
            f"- `正文/`：存放各章节 TXT 文件\n"
            f"- `参考书籍与设定/`（或 `设定/`、`角色/`）：存放参考书籍、同人设定、酒馆角色卡、世界观\n"
            f"- `参考文风/`：存放文风样本\n"
            f"创作或改稿时请优先查阅设定与文风目录保持一致性，修改或新增章节时直接读写对应 TXT 文件。\n"
        )

    if excerpt_context:
        chapter = excerpt_context.get("chapter_id", "")
        selected = excerpt_context.get("selected_text", "")
        before = excerpt_context.get("context_before", "")
        after = excerpt_context.get("context_after", "")
        instruction = excerpt_context.get("instruction", "")
        parts.append(
            f"[阅读器划词改稿请求]\n"
            f"目标章节：{chapter}\n"
            + (f"上文参考：\n{before}\n" if before else "")
            + f"选中原文：\n\"\"\"\n{selected}\n\"\"\"\n"
            + (f"下文参考：\n{after}\n" if after else "")
            + f"作者修改意见：{instruction or user_text}\n"
            + "请直接定位并修改该章节文件中的对应段落，完成后简要说明改动点。"
        )
    elif user_text.strip():
        parts.append(user_text.strip())

    if attachment_paths:
        files_desc = "\n".join(f"- {p}" for p in attachment_paths)
        parts.append(f"[用户附加的本地文件/图片]\n请读取并参考以下附件：\n{files_desc}")

    return "\n\n".join(parts)


def build_history_recovery_prompt(
    base_prompt: str,
    project_name: str,
    project_dir: Path,
    history_messages: list[dict[str, Any]],
    max_messages: int = 8,
) -> str:
    """当 ACP 旧会话因服务重启或过期失效时，注入项目上下文与最近几轮对话摘要实现无缝续聊。"""
    snippets: list[str] = []
    for item in history_messages[-max_messages:]:
        role = str(item.get("role") or "")
        text = str(item.get("text") or "").strip()
        if not text or text.startswith("⚠️"):
            continue
        label = "用户" if role == "user" else "助手"
        if len(text) > 600:
            text = text[:600] + "...(已截断)"
        snippets.append(f"{label}：{text}")

    header = (
        f"[会话自动续接上下文]\n"
        f"当前小说：《{project_name}》（工作目录：{project_dir}）。\n"
        f"说明：本机 Antigravity 进程曾重启导致旧会话句柄失效，以下是本对话此前最近几轮记录，请无缝承接继续完成用户的最新指令。"
    )
    if snippets:
        header += "\n\n" + "\n".join(snippets)
    return f"{header}\n\n[用户最新指令]\n{base_prompt}"


def build_agy_subprocess_env() -> dict[str, str]:
    """构造 agy acp 守护进程环境变量：走 TUN 直连避免 7890 卡死，并关闭 Go ML-KEM 大包分片。"""
    env = os.environ.copy()
    env.setdefault("PYTHONIOENCODING", "utf-8")
    for key in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"):
        env.pop(key, None)
    env["NO_PROXY"] = "localhost,127.0.0.1,::1"
    env["no_proxy"] = "localhost,127.0.0.1,::1"
    env["GODEBUG"] = "tlsmlkem=0"
    return env


SUBAGENT_TOOL_KEYWORDS = (
    "invoke_subagent",
    "run_workflow",
    "swarm",
    "subagent",
)


def _extract_subagent_info(title: str, raw_input: dict[str, Any]) -> tuple[str, str] | None:
    lower_title = title.lower()
    is_subagent = any(kw in lower_title for kw in SUBAGENT_TOOL_KEYWORDS)
    if not is_subagent and "Role" not in raw_input and "role" not in raw_input and "TypeName" not in raw_input:
        return None
    role = str(
        raw_input.get("Role")
        or raw_input.get("role")
        or raw_input.get("TypeName")
        or raw_input.get("name")
        or title
    ).strip()
    summary = str(
        raw_input.get("Prompt")
        or raw_input.get("prompt")
        or raw_input.get("Description")
        or raw_input.get("brief")
        or raw_input.get("title")
        or ""
    ).strip()
    return role or "子代理", summary[:120]


def parse_acp_session_update(update: dict[str, Any]) -> list[AgentEvent]:
    """将 ACP `session/update` 通知的 `update` 对象转换为标准 AgentEvent。"""
    kind = str(update.get("sessionUpdate") or "").lower()
    events: list[AgentEvent] = []

    if kind == "agent_thought_chunk":
        content = update.get("content") or {}
        text = content.get("text") if isinstance(content, dict) else str(content)
        if text:
            events.append(AgentEvent("thought_delta", {"text": str(text)}))
        return events

    if kind == "agent_message_chunk":
        content = update.get("content") or {}
        text = content.get("text") if isinstance(content, dict) else str(content)
        if text:
            events.append(AgentEvent("text_delta", {"text": str(text)}))
        return events

    if kind == "tool_call":
        call_id = str(update.get("toolCallId") or update.get("id") or "")
        title = str(update.get("title") or update.get("name") or update.get("kind") or "tool")
        raw_input = update.get("rawInput") or update.get("input") or {}
        if not isinstance(raw_input, dict):
            raw_input = {"value": str(raw_input)}
        sub_info = _extract_subagent_info(title, raw_input)
        if sub_info:
            events.append(
                AgentEvent(
                    "subagent_update",
                    {"id": call_id, "role": sub_info[0], "summary": sub_info[1], "status": "running"},
                )
            )
        events.append(AgentEvent("tool_call", {"id": call_id, "name": title, "args": raw_input}))
        return events

    if kind == "tool_call_update":
        status = str(update.get("status") or "").lower()
        if status in ("completed", "failed", "error"):
            call_id = str(update.get("toolCallId") or update.get("id") or "")
            title = str(update.get("title") or update.get("name") or "tool")
            ok = status == "completed"
            events.append(AgentEvent("tool_result", {"id": call_id, "name": title, "ok": ok}))
            events.append(
                AgentEvent(
                    "subagent_update",
                    {"id": call_id, "status": "completed" if ok else "failed"},
                )
            )
        return events

    return events


class AgyAcpBackend:
    """常驻 `agy acp` 守护进程驱动：零冷启动、完整模型同步、多会话并发流式输出。"""

    def __init__(self, agy_bin: str = "agy", default_cwd: Path | None = None) -> None:
        self.agy_bin = agy_bin
        self.default_cwd = default_cwd or Path.cwd()
        self._proc: asyncio.subprocess.Process | None = None
        self._reader_task: asyncio.Task[None] | None = None
        self._write_lock = asyncio.Lock()
        self._start_lock = asyncio.Lock()
        self._next_id = 1
        self._pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self._session_queues: dict[str, asyncio.Queue[AgentEvent | None]] = {}
        self._local_to_acp_session: dict[str, str] = {}
        self._cached_models: list[dict[str, str]] = []
        self._default_model: str = "gemini-4-neon-high"
        self._oauth_token_path: Path = Path(
            os.environ.get(
                "NOVELAGY_AGY_OAUTH_FILE",
                str(Path.home() / ".gemini" / "antigravity-cli" / "antigravity-oauth-token"),
            )
        )
        self._agm_data_dir: Path = Path(
            os.environ.get(
                "NOVELAGY_AGM_DATA_DIR",
                str(Path.home() / ".local" / "antigravity-server" / "data"),
            )
        )
        self._last_agm_account_id: str | None = self._read_agm_current_account_id()
        self._active_account_fingerprint: tuple[str, str] | None = None

    def _read_agm_current_account_id(self) -> str | None:
        idx_file = self._agm_data_dir / "accounts.json"
        if not idx_file.is_file():
            return None
        try:
            data = json.loads(idx_file.read_text(encoding="utf-8"))
            cid = str(data.get("current_account_id") or "").strip()
            return cid or None
        except Exception:
            return None

    def _sync_from_agm_if_changed(self) -> bool:
        """监测 Antigravity-Manager 的 current_account_id 变更，自动同步到 agy-cli 凭证文件。"""
        current_id = self._read_agm_current_account_id()
        if not current_id:
            return False
        if self._last_agm_account_id is None:
            self._last_agm_account_id = current_id
            return False
        if current_id == self._last_agm_account_id:
            return False

        acc_file = self._agm_data_dir / "accounts" / f"{current_id}.json"
        if not acc_file.is_file():
            return False
        try:
            acc = json.loads(acc_file.read_text(encoding="utf-8"))
            tok = acc.get("token") if isinstance(acc.get("token"), dict) else {}
            access_token = str(tok.get("access_token") or "").strip()
            refresh_token = str(tok.get("refresh_token") or "").strip()
            if not refresh_token and not access_token:
                return False

            existing_auth_method = "consumer"
            if self._oauth_token_path.is_file():
                try:
                    prev = json.loads(self._oauth_token_path.read_text(encoding="utf-8"))
                    if prev.get("auth_method"):
                        existing_auth_method = str(prev["auth_method"])
                except Exception:
                    pass

            exp_ts = tok.get("expiry_timestamp")
            if isinstance(exp_ts, (int, float)) and exp_ts > 0:
                expiry_iso = datetime.fromtimestamp(float(exp_ts), tz=timezone.utc).isoformat().replace("+00:00", "Z")
            else:
                expiry_iso = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")

            payload = {
                "token": {
                    "access_token": access_token,
                    "token_type": str(tok.get("token_type") or "Bearer"),
                    "refresh_token": refresh_token,
                    "expiry": expiry_iso,
                    "expires_in": int(tok.get("expires_in") or 3599),
                },
                "auth_method": existing_auth_method,
                "id_token_email": str(acc.get("email") or tok.get("email") or ""),
            }
            self._oauth_token_path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self._oauth_token_path.with_suffix(".tmp")
            tmp.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
            if os.name != "nt":
                os.chmod(tmp, 0o600)
            tmp.replace(self._oauth_token_path)
            self._last_agm_account_id = current_id
            print(f"[NovelAGY] 检测到 Antigravity-Manager 切号，已自动同步至 agy-cli 凭证 ({payload['id_token_email'] or current_id[:8]})")
            return True
        except Exception as exc:
            print(f"[NovelAGY] 同步 Antigravity-Manager 切号失败: {exc!r}")
            return False

    def _read_account_fingerprint(self) -> tuple[str, str] | None:
        """提取 agy-cli 账号身份指纹 (email, sha256(refresh_token))；同号常规续期 access_token 不会误触发重启。"""
        if not self._oauth_token_path.is_file():
            return None
        try:
            data = json.loads(self._oauth_token_path.read_text(encoding="utf-8"))
            email = str(data.get("id_token_email") or "").strip().lower()
            tok = data.get("token") if isinstance(data.get("token"), dict) else {}
            rt = str(tok.get("refresh_token") or "").strip()
            rt_hash = hashlib.sha256(rt.encode("utf-8")).hexdigest()[:16] if rt else ""
            return (email, rt_hash)
        except Exception:
            return None

    def resolve_binary(self) -> str:
        found = shutil.which(self.agy_bin)
        return found or self.agy_bin

    async def start(self) -> None:
        """启动并初始化常驻 `agy acp` 进程（幂等；检测到切号且空闲时自动热重启加载新账号）。"""
        async with self._start_lock:
            self._sync_from_agm_if_changed()
            current_fp = self._read_account_fingerprint()
            account_switched = (
                self._active_account_fingerprint is not None
                and current_fp is not None
                and current_fp != self._active_account_fingerprint
                and not self._session_queues
            )
            reader_alive = self._reader_task is not None and not self._reader_task.done()
            if self._proc is not None and self._proc.returncode is None and reader_alive and not account_switched:
                return
            if account_switched:
                print("[NovelAGY] 检测到 agy-cli 账号凭证已切换，正在空闲热重启 Antigravity ACP 引擎...")
                self._cached_models.clear()
            if self._proc is not None or self._reader_task is not None:
                await self.stop()
            # 新启 ACP 进程后，旧进程内存中的 sessionId 均已失效
            self._local_to_acp_session.clear()
            self._active_account_fingerprint = current_fp
            cmd = [
                self.resolve_binary(),
                "acp",
                "--dangerously-skip-permissions",
                "--include-default-customizations=false",
                "--disable-telemetry",
            ]
            env = build_agy_subprocess_env()
            print(f"[NovelAGY] 正在启动常驻 Antigravity ACP 引擎: {' '.join(cmd)}")
            self._proc = await asyncio.create_subprocess_exec(
                *cmd,
                cwd=str(self.default_cwd if self.default_cwd.exists() else Path.cwd()),
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL,
                limit=64 * 1024 * 1024,  # 64MB 行缓冲，避免长章节/tool_call 超过 64KB 默认上限炸毁读循环
                env=env,
            )
            self._reader_task = asyncio.create_task(self._read_loop())
            await self._rpc(
                "initialize",
                {"protocolVersion": 1, "clientCapabilities": {}},
                timeout=30.0,
            )
            print("[NovelAGY] Antigravity ACP 引擎已就绪")

    async def stop(self) -> None:
        """停止常驻 ACP 进程。"""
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
        req_id = self._next_id
        self._next_id += 1
        fut: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
        self._pending[req_id] = fut
        await self._send_raw({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
        try:
            resp = await asyncio.wait_for(fut, timeout=timeout)
        finally:
            self._pending.pop(req_id, None)
        if "error" in resp and resp["error"]:
            err = resp["error"]
            msg = err.get("message") if isinstance(err, dict) else str(err)
            raise RuntimeError(msg or f"ACP RPC {method} 失败")
        return resp.get("result") or {}

    async def _notify(self, method: str, params: dict[str, Any]) -> None:
        await self._send_raw({"jsonrpc": "2.0", "method": method, "params": params})

    async def _read_loop(self) -> None:
        proc = self._proc
        assert proc is not None and proc.stdout is not None
        exit_reason = "Antigravity ACP 进程已退出"
        try:
            while True:
                try:
                    raw_line = await proc.stdout.readline()
                except ValueError as exc:
                    # 极端超长单行兜底（超过 64MB）：跳过该残片而不崩溃整个读循环
                    print(f"[NovelAGY] ACP 输出单行超限已跳过: {exc!r}")
                    continue
                if not raw_line:
                    break
                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if not isinstance(obj, dict):
                    continue

                if "id" in obj and obj["id"] in self._pending:
                    fut = self._pending.get(obj["id"])
                    if fut and not fut.done():
                        fut.set_result(obj)
                    continue

                if obj.get("method") == "session/update":
                    params = obj.get("params") or {}
                    sid = str(params.get("sessionId") or "")
                    update = params.get("update") or {}
                    q = self._session_queues.get(sid)
                    if q is not None:
                        for ev in parse_acp_session_update(update):
                            await q.put(ev)
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            exit_reason = f"Antigravity ACP 通信异常: {exc!r}"
            print(f"[NovelAGY] {exit_reason}")
        finally:
            # 读循环一旦结束，立即清理可能仍存活的僵尸子进程，避免后续请求假死
            if self._proc is proc:
                if proc.returncode is None:
                    try:
                        proc.terminate()
                    except Exception:
                        pass
                self._proc = None
                self._local_to_acp_session.clear()
            for fut in list(self._pending.values()):
                if not fut.done():
                    fut.set_exception(RuntimeError(exit_reason))
            for q in list(self._session_queues.values()):
                await q.put(None)

    def _update_models_cache(self, session_result: dict[str, Any]) -> None:
        models_block = session_result.get("models") or {}
        avail = models_block.get("availableModels") or []
        parsed: list[dict[str, str]] = []
        for item in avail:
            if not isinstance(item, dict):
                continue
            mid = str(item.get("modelId") or "").strip()
            name = str(item.get("name") or mid).strip()
            if mid:
                parsed.append({"id": mid, "name": name})
        if parsed:
            self._cached_models = parsed
        cur = str(models_block.get("currentModelId") or "").strip()
        if cur:
            self._default_model = cur

    async def list_models(self, force_refresh: bool = False) -> list[dict[str, str]]:
        """通过常驻 ACP 获取本机 Antigravity 真实模型列表。"""
        if not force_refresh and self._cached_models:
            return self._cached_models
        try:
            await self.start()
            cwd = self.default_cwd if self.default_cwd.exists() else Path.cwd()
            res = await self._rpc("session/new", {"cwd": str(cwd), "mcpServers": []}, timeout=45.0)
            self._update_models_cache(res)
            if self._cached_models:
                return self._cached_models
        except Exception as exc:
            print(f"[NovelAGY] 拉取 ACP 模型列表失败: {exc}")
        return self._cached_models or DEFAULT_FALLBACK_MODELS

    async def cancel(self, local_conv_id: str) -> bool:
        sid = self._local_to_acp_session.get(local_conv_id)
        if sid and self._proc and self._proc.returncode is None:
            try:
                await self._notify("session/cancel", {"sessionId": sid})
                return True
            except Exception:
                return False
        return False

    async def _create_new_session(self, local_conv_id: str, cwd: Path) -> str:
        res = await self._rpc("session/new", {"cwd": str(cwd), "mcpServers": []}, timeout=45.0)
        self._update_models_cache(res)
        sid = str(res.get("sessionId") or "")
        if not sid:
            raise RuntimeError("ACP session/new 未返回 sessionId")
        self._local_to_acp_session[local_conv_id] = sid
        # 默认切换为 accept-edits，确保写作/改稿时可直接读写本地小说文件
        try:
            await self._rpc("session/set_mode", {"sessionId": sid, "modeId": "accept-edits"}, timeout=10.0)
        except Exception:
            pass
        return sid

    async def _ensure_session(self, local_conv_id: str, cwd: Path, saved_session_id: str | None) -> tuple[str, bool]:
        existing = self._local_to_acp_session.get(local_conv_id)
        if existing:
            return existing, False
        if saved_session_id:
            try:
                res = await self._rpc(
                    "session/load",
                    {"sessionId": saved_session_id, "cwd": str(cwd), "mcpServers": []},
                    timeout=30.0,
                )
                self._update_models_cache(res)
                loaded_sid = str(res.get("sessionId") or saved_session_id)
                self._local_to_acp_session[local_conv_id] = loaded_sid
                return loaded_sid, False
            except Exception:
                pass

        sid = await self._create_new_session(local_conv_id, cwd)
        return sid, bool(saved_session_id)

    @staticmethod
    def _is_session_not_found(exc: Exception) -> bool:
        return "session not found" in str(exc).lower()

    async def _apply_model(self, sid: str, model: str) -> None:
        if not model:
            return
        try:
            await self._rpc("session/set_model", {"sessionId": sid, "modelId": model}, timeout=15.0)
        except Exception as exc:
            if self._is_session_not_found(exc):
                raise
            print(f"[NovelAGY] 切换模型 {model} 警告（继续使用默认模型）: {exc!r}")

    async def stream_chat(
        self,
        local_conv_id: str,
        prompt: str,
        cwd: Path,
        agy_conversation_id: str | None = None,
        model: str = "gemini-4-neon-high",
        effort: str = "medium",
        recovery_prompt: str | None = None,
    ) -> AsyncIterator[AgentEvent]:
        del effort  # ACP 模型 ID 已内置思考等级后缀
        try:
            await self.start()
            sid, recreated = await self._ensure_session(local_conv_id, cwd, agy_conversation_id)
        except Exception as exc:
            yield AgentEvent("error", {"message": f"启动本机 Antigravity 失败：{exc}"})
            return

        effective_prompt = recovery_prompt if (recreated and recovery_prompt) else prompt

        async def _recover_session(stale_sid: str) -> tuple[str, bool]:
            """旧句柄报 Session not found 时，先尝试 session/load 从硬盘恢复原对话，失败再新建。"""
            self._local_to_acp_session.pop(local_conv_id, None)
            target_id = agy_conversation_id or stale_sid
            if target_id:
                try:
                    res = await self._rpc(
                        "session/load",
                        {"sessionId": target_id, "cwd": str(cwd), "mcpServers": []},
                        timeout=30.0,
                    )
                    self._update_models_cache(res)
                    loaded_sid = str(res.get("sessionId") or target_id)
                    self._local_to_acp_session[local_conv_id] = loaded_sid
                    print(f"[NovelAGY] 已从本地持久化记录恢复 ACP 会话: {loaded_sid}")
                    return loaded_sid, False
                except Exception:
                    pass
            new_sid = await self._create_new_session(local_conv_id, cwd)
            return new_sid, True

        for attempt in range(2):
            try:
                await self._apply_model(sid, model)
            except Exception as exc:
                if attempt == 0 and self._is_session_not_found(exc):
                    try:
                        sid, newly_created = await _recover_session(sid)
                        if newly_created and recovery_prompt:
                            effective_prompt = recovery_prompt
                        continue
                    except Exception as create_exc:
                        yield AgentEvent("error", {"message": f"恢复 Antigravity 会话失败：{create_exc}"})
                        return
                yield AgentEvent("error", {"message": str(exc)})
                return

            queue: asyncio.Queue[AgentEvent | None] = asyncio.Queue()
            self._session_queues[sid] = queue

            prompt_task = asyncio.create_task(
                self._rpc(
                    "session/prompt",
                    {"sessionId": sid, "prompt": [{"type": "text", "text": effective_prompt}]},
                    timeout=1800.0,
                )
            )

            def _on_done(_t: asyncio.Task[Any], q: asyncio.Queue[AgentEvent | None] = queue) -> None:
                q.put_nowait(None)

            prompt_task.add_done_callback(_on_done)

            emitted_any = False
            retry_with_recovery = False
            try:
                while True:
                    ev = await queue.get()
                    if ev is None:
                        break
                    emitted_any = True
                    yield ev

                try:
                    result = await prompt_task
                    yield AgentEvent(
                        "done",
                        {
                            "agy_conversation_id": sid,
                            "response": "",
                            "usage": result.get("usage", {}),
                        },
                    )
                    return
                except Exception as exc:
                    if attempt == 0 and not emitted_any and self._is_session_not_found(exc):
                        print(f"[NovelAGY] ACP 会话 {sid} 不在当前内存，尝试从本地恢复...")
                        retry_with_recovery = True
                    else:
                        err_data: dict[str, Any] = {"message": str(exc)}
                        if not self._is_session_not_found(exc):
                            err_data["agy_conversation_id"] = sid
                        else:
                            self._local_to_acp_session.pop(local_conv_id, None)
                        yield AgentEvent("error", err_data)
                        return
            finally:
                self._session_queues.pop(sid, None)
                if not prompt_task.done():
                    prompt_task.cancel()

            if retry_with_recovery:
                try:
                    sid, newly_created = await _recover_session(sid)
                    if newly_created and recovery_prompt:
                        effective_prompt = recovery_prompt
                except Exception as create_exc:
                    yield AgentEvent("error", {"message": f"恢复 Antigravity 会话失败：{create_exc}"})
                    return
