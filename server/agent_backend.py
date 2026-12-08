"""Antigravity 常驻 ACP（Agent Client Protocol）后端：直接驱动本机 `agy acp` 守护进程。"""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import time
from dataclasses import dataclass, field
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

    def resolve_binary(self) -> str:
        found = shutil.which(self.agy_bin)
        return found or self.agy_bin

    async def start(self) -> None:
        """启动并初始化常驻 `agy acp` 进程（幂等）。"""
        async with self._start_lock:
            if self._proc is not None and self._proc.returncode is None:
                return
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
                stderr=asyncio.subprocess.PIPE,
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
        assert self._proc is not None and self._proc.stdout is not None
        try:
            while True:
                raw_line = await self._proc.stdout.readline()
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
        finally:
            for fut in list(self._pending.values()):
                if not fut.done():
                    fut.set_exception(RuntimeError("Antigravity ACP 进程已退出"))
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

    async def _ensure_session(self, local_conv_id: str, cwd: Path, saved_session_id: str | None) -> str:
        existing = self._local_to_acp_session.get(local_conv_id)
        if existing:
            return existing
        if saved_session_id:
            try:
                res = await self._rpc(
                    "session/load",
                    {"sessionId": saved_session_id, "cwd": str(cwd), "mcpServers": []},
                    timeout=30.0,
                )
                self._update_models_cache(res)
                self._local_to_acp_session[local_conv_id] = saved_session_id
                return saved_session_id
            except Exception:
                pass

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

    async def stream_chat(
        self,
        local_conv_id: str,
        prompt: str,
        cwd: Path,
        agy_conversation_id: str | None = None,
        model: str = "gemini-4-neon-high",
        effort: str = "medium",
    ) -> AsyncIterator[AgentEvent]:
        del effort  # ACP 模型 ID 已内置思考等级后缀
        try:
            await self.start()
            sid = await self._ensure_session(local_conv_id, cwd, agy_conversation_id)
        except Exception as exc:
            yield AgentEvent("error", {"message": f"启动本机 Antigravity 失败：{exc}"})
            return

        if model:
            try:
                await self._rpc("session/set_model", {"sessionId": sid, "modelId": model}, timeout=15.0)
            except Exception as exc:
                print(f"[NovelAGY] 切换模型 {model} 警告（继续使用默认模型）: {exc}")

        queue: asyncio.Queue[AgentEvent | None] = asyncio.Queue()
        self._session_queues[sid] = queue

        prompt_task = asyncio.create_task(
            self._rpc(
                "session/prompt",
                {"sessionId": sid, "prompt": [{"type": "text", "text": prompt}]},
                timeout=1800.0,
            )
        )

        def _on_done(_t: asyncio.Task[Any]) -> None:
            queue.put_nowait(None)

        prompt_task.add_done_callback(_on_done)

        try:
            while True:
                ev = await queue.get()
                if ev is None:
                    break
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
            except Exception as exc:
                yield AgentEvent("error", {"message": str(exc), "agy_conversation_id": sid})
        finally:
            self._session_queues.pop(sid, None)
            if not prompt_task.done():
                prompt_task.cancel()
