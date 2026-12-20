"""Adapter for the Gemini API over plain HTTP, authenticated by an API key.

Not the ``google-genai`` SDK, for three reasons that each cost a broken run:

- Gemini 3 signs its function calls (``thoughtSignature``) and refuses a
  history whose calls come back unsigned. The runner's ``ToolUseBlock`` has no
  room for one, so the signatures are kept here by call id; a call this process
  did not see (a restored session, another model's turn) is sent with Google's
  documented placeholder that skips the check.
- Tool schemas go out as ``parametersJsonSchema``, which takes JSON Schema as
  written; ``parameters`` accepts an OpenAPI subset and refuses
  ``additionalProperties``, ``$ref`` and friends.
- The reply streams as SSE, thoughts included, so a thinking model shows its
  reasoning instead of a frozen spinner, and needs no optional install.
"""

from __future__ import annotations

import asyncio
import base64
import json
import uuid
from collections import OrderedDict
from collections.abc import AsyncIterator
from pathlib import Path
from typing import Any

import httpx

from openagent.core.logging import logger
from openagent.core.types import (
    ContentBlock,
    ImageBlock,
    Message,
    TextBlock,
    ToolDef,
    ToolUseBlock,
    VideoBlock,
)
from openagent.provider.base import BaseProvider
from openagent.provider.stall import is_stall, stall_guard_transport
from openagent.providers.events import (
    CallClock,
    ProviderError,
    ProviderMessageCompleted,
    ProviderMessageStarted,
    ProviderReasoningDelta,
    ProviderStreamEvent,
    ProviderTextDelta,
    ProviderToolCall,
    ProviderUsage,
)

GEMINI_BASE_URL = "https://generativelanguage.googleapis.com/v1beta"

#: Gemini's documented placeholder for a function call whose signature is not
#: known: the model accepts the history without validating that call.
SKIP_SIGNATURE = "skip_thought_signature_validator"

# call id -> thoughtSignature. Module-level because the service builds a
# provider per run, and a session's next run must send the last run's calls back
# signed. Bounded: a long-lived service would otherwise keep every call forever.
_SIGNATURES: OrderedDict[str, str] = OrderedDict()
_SIGNATURES_MAX = 4096

# The longest server-suggested wait worth sleeping through before asking again.
# A longer one is a spent quota, and waiting would hold the run.
_MAX_RETRY_DELAY = 10.0

# Gemini models the listing returns that cannot drive a coding agent.
_NOT_FOR_CHAT = (
    "embedding", "tts", "image", "live", "native-audio", "aqa",
    "banana", "transcribe", "robotics", "computer-use",
)


class GeminiError(RuntimeError):
    """The Gemini API refused the request, in Google's words."""


def _remember_signature(call_id: str, signature: str) -> None:
    _SIGNATURES[call_id] = signature
    _SIGNATURES.move_to_end(call_id)
    while len(_SIGNATURES) > _SIGNATURES_MAX:
        _SIGNATURES.popitem(last=False)


def _error_text(response: httpx.Response) -> str:
    """Google's own message for a failed call, not a bare status line."""
    try:
        error = response.json().get("error") or {}
    except (ValueError, AttributeError):
        error = {}
    message = error.get("message") if isinstance(error, dict) else None
    status = error.get("status") if isinstance(error, dict) else None
    detail = message or response.text[:400] or response.reason_phrase
    return f"Gemini {response.status_code}{f' {status}' if status else ''}: {detail}"


def _retry_delay(response: httpx.Response) -> float | None:
    """The wait a 429/5xx suggests, when it is short enough to wait out."""
    if response.status_code >= 500:
        return 1.0
    if response.status_code != 429:
        return None
    try:
        details = (response.json().get("error") or {}).get("details") or []
    except (ValueError, AttributeError):
        return None
    for detail in details:
        if isinstance(detail, dict) and str(detail.get("@type", "")).endswith("RetryInfo"):
            try:
                delay = float(str(detail.get("retryDelay") or "").rstrip("s"))
            except ValueError:
                return None
            return delay if delay <= _MAX_RETRY_DELAY else None
    return None


# ------------------------------------------------------------------ listing


def parse_models(payload: Any) -> list[dict[str, Any]]:
    """``GET /models`` -> ``[{"model", "label", "context_window", "max_output_tokens", "reasoning"}]``.

    Only models that generate content and can hold a conversation: the listing
    also carries embedders, speech and image models.
    """
    out: list[dict[str, Any]] = []
    for entry in payload.get("models") or [] if isinstance(payload, dict) else []:
        name = str(entry.get("name") or "").removeprefix("models/")
        if not name.startswith("gemini-") or any(word in name for word in _NOT_FOR_CHAT):
            continue
        if "generateContent" not in (entry.get("supportedGenerationMethods") or []):
            continue
        out.append({
            "model": name,
            "label": entry.get("displayName") or name,
            "context_window": int(entry.get("inputTokenLimit") or 0),
            "max_output_tokens": int(entry.get("outputTokenLimit") or 0),
            "reasoning": bool(entry.get("thinking")),
        })
    return out


# ------------------------------------------------------------------ messages


def _media_part(mime_type: str, data: str) -> dict[str, Any]:
    return {"inlineData": {"mimeType": mime_type, "data": data}}


def _video_part(block: VideoBlock) -> dict[str, Any] | None:
    try:
        data = base64.b64encode(Path(block.path).read_bytes()).decode("ascii")
    except OSError as exc:
        logger.warning(f"Could not read video {block.path}: {exc}")
        return None
    return _media_part(block.mime_type, data)


def _user_parts(blocks: list[ContentBlock] | str) -> list[dict[str, Any]]:
    if isinstance(blocks, str):
        return [{"text": blocks}] if blocks else []
    parts: list[dict[str, Any]] = []
    for block in blocks:
        if isinstance(block, TextBlock) and block.text:
            parts.append({"text": block.text})
        elif isinstance(block, ImageBlock):
            parts.append(_media_part(block.mime_type, block.data))
        elif isinstance(block, VideoBlock):
            part = _video_part(block)
            if part:
                parts.append(part)
    return parts


def convert_messages(messages: list[Message], system_prompt: str = "") -> tuple[list[dict[str, Any]], str]:
    """Canonical history -> Gemini ``contents`` and the system instruction.

    Consecutive turns of one role are merged: Gemini wants every function
    response of a step in the one turn after its calls, and the runner may
    store them as separate messages.
    """
    system: list[str] = [system_prompt] if system_prompt else []
    contents: list[dict[str, Any]] = []
    names: dict[str, str] = {}

    def add(role: str, parts: list[dict[str, Any]]) -> None:
        if not parts:
            return
        if contents and contents[-1]["role"] == role:
            contents[-1]["parts"].extend(parts)
        else:
            contents.append({"role": role, "parts": parts})

    for msg in messages:
        if msg.role == "system":
            if msg.text:
                system.append(msg.text)
        elif msg.role == "user":
            add("user", _user_parts(msg.content))
        elif msg.role == "assistant":
            parts: list[dict[str, Any]] = []
            if isinstance(msg.content, str):
                if msg.content:
                    parts.append({"text": msg.content})
            else:
                for block in msg.content:
                    if isinstance(block, TextBlock) and block.text:
                        parts.append({"text": block.text})
            calls = msg.tool_calls
            signed = any(call.id in _SIGNATURES for call in calls)
            for index, call in enumerate(calls):
                names[call.id] = call.name
                part: dict[str, Any] = {"functionCall": {"name": call.name, "args": call.arguments or {}}}
                signature = _SIGNATURES.get(call.id)
                if signature is None and index == 0 and not signed:
                    # Only the first call of a step is signed; so is the placeholder.
                    signature = SKIP_SIGNATURE
                if signature:
                    part["thoughtSignature"] = signature
                parts.append(part)
            add("model", parts)
        elif msg.role == "tool_result":
            parts = []
            for result in msg.tool_results:
                name = result.tool_name or names.get(result.tool_use_id) or result.tool_use_id
                key = "error" if result.is_error else "output"
                parts.append({"functionResponse": {"name": name, "response": {key: result.content}}})
            # A screenshot or image a tool returned rides along with its result.
            if not isinstance(msg.content, str):
                parts.extend(_user_parts([b for b in msg.content if isinstance(b, (ImageBlock, VideoBlock))]))
            add("user", parts)

    return contents, "\n\n".join(s for s in system if s)


def convert_tools(tools: list[ToolDef]) -> list[dict[str, Any]]:
    """One tool entry holding every declaration, schemas as written."""
    return [{
        "functionDeclarations": [
            {"name": t.name, "description": t.description, "parametersJsonSchema": t.parameters}
            for t in tools
        ]
    }]


def thinking_config(model: str, effort: str | None) -> dict[str, Any]:
    """Map the runner's ``reasoning_effort`` onto Gemini's thinking settings.

    Gemini 3 takes a level (Pro knows only low and high); 2.5 takes a token
    budget, which Flash may set to 0 and Pro may not.
    """
    config: dict[str, Any] = {"includeThoughts": True}
    if not effort:
        return config
    if model.startswith("gemini-2"):
        pro = "pro" in model
        budgets = {
            "none": 128 if pro else 0, "minimal": 512, "low": 1024,
            "medium": 8192, "high": 24576, "xhigh": 32768 if pro else 24576, "max": -1,
        }
        budget = budgets.get(effort)
        if budget is not None:
            config["thinkingBudget"] = budget
            if budget == 0:
                config["includeThoughts"] = False
        return config
    config["thinkingLevel"] = "low" if effort in ("none", "minimal", "low") else "high"
    return config


# ------------------------------------------------------------------ provider


class GeminiRestProvider(BaseProvider):
    """Gemini API (AI Studio key) over HTTP and SSE."""

    def __init__(
        self,
        model: str,
        api_key: str | None,
        *,
        base_url: str | None = None,
        default_headers: dict[str, str] | None = None,
        max_retries: int = 2,
        transport: httpx.AsyncBaseTransport | None = None,
        **kwargs: Any,
    ) -> None:
        super().__init__(model=model, api_key=api_key, **kwargs)
        self._base_url = (base_url or GEMINI_BASE_URL).rstrip("/")
        self._headers = dict(default_headers or {})
        self._max_retries = max_retries
        self._client = httpx.AsyncClient(
            timeout=httpx.Timeout(600.0, connect=30.0),
            transport=stall_guard_transport(httpx, transport or httpx.AsyncHTTPTransport()),
        )

    def _body(
        self, messages: list[Message], tools: list[ToolDef] | None, system_prompt: str, kwargs: dict[str, Any]
    ) -> dict[str, Any]:
        contents, system = convert_messages(messages, system_prompt)
        generation: dict[str, Any] = {
            "thinkingConfig": thinking_config(self.model, kwargs.pop("reasoning_effort", None)),
        }
        max_tokens = kwargs.pop("max_tokens", None) or kwargs.pop("max_output_tokens", None)
        if max_tokens:
            generation["maxOutputTokens"] = int(max_tokens)
        for name, key in (("temperature", "temperature"), ("top_p", "topP"), ("stop", "stopSequences")):
            if kwargs.get(name) is not None:
                generation[key] = kwargs.pop(name)
        # The runner's session_id and anything else are not Gemini fields, and
        # the API refuses a field it does not know.
        body: dict[str, Any] = {"contents": contents, "generationConfig": generation}
        if system:
            body["systemInstruction"] = {"parts": [{"text": system}]}
        if tools:
            body["tools"] = convert_tools(tools)
        return body

    async def chat(
        self,
        messages: list[Message],
        tools: list[ToolDef] | None = None,
        system_prompt: str = "",
        **kwargs: Any,
    ) -> Message:
        text: list[str] = []
        calls: list[ContentBlock] = []
        async for event in self.stream(messages, tools, system_prompt, **kwargs):
            if isinstance(event, ProviderTextDelta):
                text.append(event.delta)
            elif isinstance(event, ProviderToolCall):
                calls.append(ToolUseBlock(id=event.id, name=event.name, arguments=event.arguments))
            elif isinstance(event, ProviderError):
                raise GeminiError(event.error)
        blocks: list[ContentBlock] = [TextBlock(text="".join(text))] if text else []
        return Message(role="assistant", content=[*blocks, *calls] or [TextBlock(text="")])

    async def _open_stream(self, body: dict[str, Any]) -> httpx.Response:
        """POST the request, waiting out a short rate limit, and return the
        response with its body unread."""
        if not self.api_key:
            raise GeminiError("no Gemini API key; add one in Settings or set GEMINI_API_KEY")
        attempt = 0
        while True:
            request = self._client.build_request(
                "POST",
                f"{self._base_url}/models/{self.model}:streamGenerateContent",
                params={"alt": "sse"},
                json=body,
                # A header, not `?key=`: a URL ends up in logs.
                headers={**self._headers, "x-goog-api-key": self.api_key},
            )
            response = await self._client.send(request, stream=True)
            if response.status_code < 400:
                return response
            await response.aread()
            await response.aclose()
            delay = _retry_delay(response)
            if delay is not None and attempt < self._max_retries:
                attempt += 1
                await asyncio.sleep(delay * attempt)
                continue
            raise GeminiError(_error_text(response))

    async def stream(
        self,
        messages: list[Message],
        tools: list[ToolDef] | None = None,
        system_prompt: str = "",
        **kwargs: Any,
    ) -> AsyncIterator[ProviderStreamEvent]:
        message_id = f"msg_{uuid.uuid4().hex[:24]}"
        yield ProviderMessageStarted(message_id=message_id)

        usage: dict[str, Any] = {}
        finish: str | None = None
        produced = False
        clock = CallClock()
        try:
            response = await self._open_stream(self._body(messages, tools, system_prompt, dict(kwargs)))
            try:
                async for payload in _sse_payloads(response):
                    usage = payload.get("usageMetadata") or usage
                    for candidate in payload.get("candidates") or []:
                        finish = candidate.get("finishReason") or finish
                        for part in (candidate.get("content") or {}).get("parts") or []:
                            for event in self._events(message_id, part):
                                clock.token()
                                produced = produced or not isinstance(event, ProviderReasoningDelta)
                                yield event
            finally:
                await response.aclose()
        except Exception as exc:
            yield ProviderError(message_id=message_id, error=str(exc), stalled=is_stall(exc))
            return

        if not produced and finish not in (None, "STOP", "MAX_TOKENS"):
            # SAFETY, MALFORMED_FUNCTION_CALL, ...: an empty reply with a reason
            # is a failure the user should read, not a silent blank turn.
            yield ProviderError(message_id=message_id, error=f"Gemini stopped without a reply ({finish})")
            return

        if usage:
            output = (usage.get("candidatesTokenCount") or 0) + (usage.get("thoughtsTokenCount") or 0)
            # Counts only: the service is remote, so a clock here would
            # measure the network, not the model.
            stats = clock.usage(
                message_id,
                input_tokens=usage.get("promptTokenCount"),
                output_tokens=output or None,
                cached_tokens=usage.get("cachedContentTokenCount"),
                measure_prefill=False,
            )
            if stats is not None:
                yield ProviderUsage(
                    message_id=stats.message_id,
                    input_tokens=stats.input_tokens,
                    output_tokens=stats.output_tokens,
                    cached_tokens=stats.cached_tokens,
                    time_to_first_token=stats.time_to_first_token,
                )
        yield ProviderMessageCompleted(message_id=message_id)

    def _events(self, message_id: str, part: dict[str, Any]) -> list[ProviderStreamEvent]:
        call = part.get("functionCall")
        if isinstance(call, dict):
            call_id = call.get("id") or f"call_{uuid.uuid4().hex[:24]}"
            if part.get("thoughtSignature"):
                _remember_signature(call_id, part["thoughtSignature"])
            args = call.get("args")
            return [ProviderToolCall(
                message_id=message_id,
                id=call_id,
                name=call.get("name") or "",
                arguments=args if isinstance(args, dict) else {},
            )]
        text = part.get("text")
        if not text:
            return []
        if part.get("thought"):
            return [ProviderReasoningDelta(message_id=message_id, delta=text)]
        return [ProviderTextDelta(message_id=message_id, delta=text)]

    # close() comes from BaseProvider: the client is an httpx.AsyncClient.


async def _sse_payloads(response: httpx.Response) -> AsyncIterator[dict[str, Any]]:
    """The JSON objects of an SSE body; an event may span several data lines."""
    buffered: list[str] = []

    def flush() -> dict[str, Any] | None:
        chunk = "\n".join(buffered)
        buffered.clear()
        try:
            payload = json.loads(chunk)
        except json.JSONDecodeError:
            logger.debug(f"Skipping malformed Gemini chunk: {chunk[:200]}")
            return None
        return payload if isinstance(payload, dict) else None

    async for line in response.aiter_lines():
        if line.startswith("data:"):
            buffered.append(line[5:].strip())
        elif not line.strip() and buffered:
            if (payload := flush()) is not None:
                yield payload
    if buffered and (payload := flush()) is not None:
        yield payload


__all__ = [
    "GEMINI_BASE_URL",
    "GeminiError",
    "GeminiRestProvider",
    "convert_messages",
    "convert_tools",
    "parse_models",
    "thinking_config",
]
