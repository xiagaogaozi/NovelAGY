"""Antigravity Agent 后端抽象与本机 `agy.exe` stream-json 驱动实现。"""

from __future__ import annotations

import asyncio
import json
import os
import shutil
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, AsyncIterator


@dataclass
class AgentEvent:
    """推送给前端的标准化流式事件。"""

    type: str  # thought_delta | text_delta | tool_call | tool_result | done | error
    data: dict[str, Any] = field(default_factory=dict)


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


def parse_agy_stream_line(line: str) -> list[AgentEvent]:
    """解析 `agy --output-format stream-json` 单行 NDJSON，产出标准化事件列表。"""
    raw = line.strip()
    if not raw:
        return []
    try:
        obj = json.loads(raw)
    except json.JSONDecodeError:
        # 非 JSON 诊断日志直接忽略或透传
        return []

    if not isinstance(obj, dict):
        return []

    event_name = str(obj.get("event") or obj.get("type") or "").lower()
    events: list[AgentEvent] = []

    # 1. 最终汇总事件（实测结构）
    if event_name == "result":
        res = obj.get("result") or obj
        status = str(res.get("status", "")).upper()
        conv_id = res.get("conversation_id") or ""
        if status == "ERROR" or res.get("error"):
            err_msg = str(res.get("error") or "AGY 执行失败")
            events.append(AgentEvent("error", {"message": err_msg, "agy_conversation_id": conv_id}))
        else:
            events.append(
                AgentEvent(
                    "done",
                    {
                        "agy_conversation_id": conv_id,
                        "response": res.get("response", ""),
                        "usage": res.get("usage", {}),
                    },
                )
            )
        return events

    # 2. 思考过程增量
    if event_name in ("thought", "thought_delta", "thinking", "thinking_delta"):
        text = obj.get("delta") or obj.get("text") or obj.get("thinking") or obj.get("thought") or ""
        if text:
            events.append(AgentEvent("thought_delta", {"text": str(text)}))
        return events

    # 3. 文本输出增量
    if event_name in ("text", "text_delta", "delta", "assistant_delta", "content_delta"):
        text = obj.get("delta") or obj.get("text") or obj.get("content") or ""
        if text:
            events.append(AgentEvent("text_delta", {"text": str(text)}))
        return events

    # 4. 工具调用与结果
    if event_name in ("tool_call", "tool_use", "function_call"):
        name = obj.get("name") or obj.get("tool") or "tool"
        args = obj.get("args") or obj.get("arguments") or obj.get("input") or {}
        call_id = obj.get("id") or obj.get("call_id") or ""
        events.append(AgentEvent("tool_call", {"id": call_id, "name": name, "args": args}))
        return events

    if event_name in ("tool_result", "function_result"):
        name = obj.get("name") or obj.get("tool") or "tool"
        call_id = obj.get("id") or obj.get("call_id") or ""
        ok = not bool(obj.get("is_error") or obj.get("error"))
        events.append(AgentEvent("tool_result", {"id": call_id, "name": name, "ok": ok}))
        return events

    # 5. 复合 message / assistant 块（部分 CLI 版本把内容包在 message.content 里）
    if event_name in ("assistant", "message"):
        msg = obj.get("message") or obj
        content = msg.get("content")
        if isinstance(content, str) and content:
            events.append(AgentEvent("text_delta", {"text": content}))
        elif isinstance(content, list):
            for block in content:
                if not isinstance(block, dict):
                    continue
                btype = str(block.get("type", "")).lower()
                if btype in ("thinking", "thought"):
                    t = block.get("thinking") or block.get("thought") or block.get("text") or ""
                    if t:
                        events.append(AgentEvent("thought_delta", {"text": str(t)}))
                elif btype == "text":
                    t = block.get("text") or ""
                    if t:
                        events.append(AgentEvent("text_delta", {"text": str(t)}))
                elif btype in ("tool_use", "tool_call"):
                    events.append(
                        AgentEvent(
                            "tool_call",
                            {
                                "id": block.get("id", ""),
                                "name": block.get("name", "tool"),
                                "args": block.get("input") or block.get("args") or {},
                            },
                        )
                    )
        return events

    # 6. 错误事件
    if event_name == "error":
        err = obj.get("error") or obj.get("message") or "未知错误"
        if isinstance(err, dict):
            err = err.get("message") or json.dumps(err, ensure_ascii=False)
        events.append(AgentEvent("error", {"message": str(err)}))

    return events


import re
import time


DEFAULT_FALLBACK_MODELS: list[dict[str, str]] = [
    {"id": "flash", "name": "flash (自动默认)"},
    {"id": "pro", "name": "pro"},
    {"id": "flash_lite", "name": "flash_lite"},
]


def parse_agy_models_output(raw: str) -> list[dict[str, str]]:
    """解析 `agy models` 文本输出为标准模型列表 `[{"id": ..., "name": ...}]`。"""
    models: list[dict[str, str]] = []
    seen: set[str] = set()
    for line in raw.splitlines():
        s = line.strip()
        if not s:
            continue
        lower = s.lower()
        if lower.startswith("fetching") or lower.startswith("available") or lower.startswith("error:") or set(s) <= {"-", "=", " ", "|"}:
            continue
        if lower.startswith("model") and ("id" in lower or "name" in lower or "alias" in lower):
            continue
        s = re.sub(r"^[-*•]\s+", "", s)
        parts = re.split(r"\s{2,}|\s*\|\s*|\s+-\s+", s, maxsplit=1)
        model_id = parts[0].strip().strip("`")
        if not model_id or (" " in model_id and len(parts) == 1):
            tokens = s.split()
            if not tokens:
                continue
            model_id = tokens[0].strip("`")
            label = s[len(tokens[0]) :].strip(" -|") or model_id
        else:
            label = parts[1].strip() if len(parts) > 1 and parts[1].strip() else model_id

        # 去掉 label 中多余重复的 model_id 前缀
        if label.lower().startswith(model_id.lower()) and len(label) > len(model_id):
            rest = label[len(model_id) :].strip(" -|()")
            if rest:
                label = rest

        if model_id and model_id not in seen:
            seen.add(model_id)
            models.append({"id": model_id, "name": label})
    return models


def _read_windows_system_proxy() -> str | None:
    """读取 Windows 系统代理设置（如 127.0.0.1:7890），避免 agy 子进程直连超时。"""
    if os.name != "nt":
        return None
    try:
        import winreg

        with winreg.OpenKey(
            winreg.HKEY_CURRENT_USER,
            r"Software\Microsoft\Windows\CurrentVersion\Internet Settings",
        ) as key:
            enabled, _ = winreg.QueryValueEx(key, "ProxyEnable")
            if not enabled:
                return None
            server, _ = winreg.QueryValueEx(key, "ProxyServer")
            server_str = str(server).strip()
            if not server_str:
                return None
            if "=" in server_str:
                for part in server_str.split(";"):
                    if part.lower().startswith("https=") or part.lower().startswith("http="):
                        server_str = part.split("=", 1)[1].strip()
                        break
            if "://" not in server_str:
                server_str = f"http://{server_str}"
            return server_str
    except OSError:
        return None


def build_agy_subprocess_env() -> dict[str, str]:
    """构造 agy.exe 运行环境变量，确保 UTF-8 编码、继承系统代理并绕过本地回环代理。"""
    env = os.environ.copy()
    env.setdefault("PYTHONIOENCODING", "utf-8")
    # 关键：必须设置 NO_PROXY 防止 agy 内部通信走 127.0.0.1:7890 导致 EOF
    env.setdefault("NO_PROXY", "localhost,127.0.0.1,::1")
    env.setdefault("no_proxy", "localhost,127.0.0.1,::1")
    if not (env.get("HTTPS_PROXY") or env.get("https_proxy") or env.get("HTTP_PROXY") or env.get("http_proxy")):
        proxy_url = _read_windows_system_proxy()
        if proxy_url:
            env["HTTP_PROXY"] = proxy_url
            env["HTTPS_PROXY"] = proxy_url
            env["http_proxy"] = proxy_url
            env["https_proxy"] = proxy_url
    return env


def _should_pass_effort(model: str, effort: str) -> bool:
    if not effort:
        return False
    lower = model.lower()
    if any(lower.endswith(suffix) for suffix in ("-low", "-medium", "-high", "-xhigh", "-max")):
        return False
    return True


class AgyCliBackend:
    """调用本机 `agy.exe` 进行流式对话与本地小说文件操作。"""

    def __init__(self, agy_bin: str = "agy") -> None:
        self.agy_bin = agy_bin
        self._active_procs: dict[str, asyncio.subprocess.Process] = {}
        self._cached_models: list[dict[str, str]] = []
        self._models_fetched_at: float = 0.0

    def resolve_binary(self) -> str:
        found = shutil.which(self.agy_bin)
        return found or self.agy_bin

    async def list_models(self, force_refresh: bool = False) -> list[dict[str, str]]:
        """调用本机 `agy models` 同步可用模型列表（带 5 分钟缓存）。"""
        now = time.time()
        if not force_refresh and self._cached_models and (now - self._models_fetched_at < 300):
            return self._cached_models

        try:
            proc = await asyncio.create_subprocess_exec(
                self.resolve_binary(),
                "models",
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env=build_agy_subprocess_env(),
            )
            stdout, _ = await asyncio.wait_for(proc.communicate(), timeout=15.0)
            text = stdout.decode("utf-8", errors="replace")
            parsed = parse_agy_models_output(text)
            if parsed:
                self._cached_models = parsed
                self._models_fetched_at = now
                return parsed
        except (OSError, asyncio.TimeoutError):
            pass
        return self._cached_models or DEFAULT_FALLBACK_MODELS

    async def cancel(self, local_conv_id: str) -> bool:
        proc = self._active_procs.get(local_conv_id)
        if proc and proc.returncode is None:
            proc.terminate()
            try:
                await asyncio.wait_for(proc.wait(), timeout=3.0)
            except asyncio.TimeoutError:
                proc.kill()
            return True
        return False

    async def stream_chat(
        self,
        local_conv_id: str,
        prompt: str,
        cwd: Path,
        agy_conversation_id: str | None = None,
        model: str = "flash",
        effort: str = "medium",
    ) -> AsyncIterator[AgentEvent]:
        cmd = [
            self.resolve_binary(),
            "--output-format",
            "stream-json",
            "--dangerously-skip-permissions",
            "--mode",
            "accept-edits",
            "--model",
            model,
        ]
        if _should_pass_effort(model, effort):
            cmd.extend(["--effort", effort])
        if agy_conversation_id:
            cmd.extend(["--conversation", agy_conversation_id])
        cmd.extend(["--print", prompt])

        env = build_agy_subprocess_env()
        max_attempts = 2
        for attempt in range(1, max_attempts + 1):
            print(f"[NovelAGY] 启动 agy (第{attempt}次): model={model}, cwd={cwd}, proxy={env.get('HTTPS_PROXY', 'none')}")

            proc = await asyncio.create_subprocess_exec(
                *cmd,
                cwd=str(cwd),
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env=env,
            )
            self._active_procs[local_conv_id] = proc
            emitted_text = False
            saw_terminal = False
            retryable_eof = False

            try:
                assert proc.stdout is not None
                while True:
                    raw_line = await proc.stdout.readline()
                    if not raw_line:
                        break
                    line = raw_line.decode("utf-8", errors="replace")
                    events = parse_agy_stream_line(line)
                    for ev in events:
                        if ev.type == "text_delta":
                            emitted_text = True
                        elif ev.type == "done":
                            saw_terminal = True
                            full_resp = str(ev.data.get("response") or "")
                            if not emitted_text and full_resp:
                                yield AgentEvent("text_delta", {"text": full_resp})
                        elif ev.type == "error":
                            err_msg = str(ev.data.get("message", ""))
                            if attempt < max_attempts and not emitted_text and ("EOF" in err_msg or "TLS handshake timeout" in err_msg):
                                retryable_eof = True
                                break
                            saw_terminal = True
                        if not retryable_eof:
                            yield ev
                    if retryable_eof:
                        break

                rc = await proc.wait()
                if retryable_eof:
                    print("[NovelAGY] 检测到代理瞬时 EOF，1.5 秒后自动重试...")
                    await asyncio.sleep(1.5)
                    continue

                if not saw_terminal:
                    stderr_text = ""
                    if proc.stderr is not None:
                        stderr_text = (await proc.stderr.read()).decode("utf-8", errors="replace").strip()
                    if rc != 0:
                        yield AgentEvent("error", {"message": stderr_text or f"agy 进程异常退出 (code={rc})"})
                    else:
                        yield AgentEvent("done", {"agy_conversation_id": agy_conversation_id or "", "response": ""})
                break
            finally:
                self._active_procs.pop(local_conv_id, None)
