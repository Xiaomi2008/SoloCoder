from __future__ import annotations

import json
import uuid
from collections.abc import AsyncIterator
from typing import Any

from openagent.core.retry import get_provider_retryable_exceptions, with_retry
from openagent.core.types import (
    ContentBlock,
    ImageBlock,
    Message,
    TextBlock,
    ToolDef,
    ToolResultBlock,
    ToolUseBlock,
)
from openagent.provider.base import BaseProvider
from openagent.provider.converter import MessageConverterMixin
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

# Sampling settings the runner may pass, which Ollama takes under `options`.
_OPTIONS = {"temperature": "temperature", "top_p": "top_p", "seed": "seed", "stop": "stop", "max_tokens": "num_predict"}
# The fields Ollama's `chat()` takes by name; anything else is a TypeError.
_NAMED = ("format", "keep_alive", "think")


def _chat_kwargs(model: str, kwargs: dict[str, Any]) -> dict[str, Any]:
    """The runner's chat-completions kwargs, in the shape Ollama's client takes.

    Its ``chat()`` refuses a keyword it does not name, so a `reasoning_effort`
    passed through failed every run with a thinking level set. Effort becomes
    ``think``: a level for gpt-oss, which takes one, on/off for the rest.
    """
    out: dict[str, Any] = {}
    effort = kwargs.pop("reasoning_effort", None)
    if effort:
        if "gpt-oss" in model:
            out["think"] = {"none": "low", "minimal": "low", "xhigh": "high", "max": "high"}.get(effort, effort)
        else:
            out["think"] = effort != "none"
    options = dict(kwargs.pop("options", None) or {})
    for name, option in _OPTIONS.items():
        if kwargs.get(name) is not None:
            options[option] = kwargs.pop(name)
    if options:
        out["options"] = options
    for name in _NAMED:
        if name in kwargs:
            out[name] = kwargs.pop(name)
    return out


class OllamaConverterMixin(MessageConverterMixin):
    """Converts between canonical message format and Ollama's chat format."""

    def convert_messages(
        self, messages: list[Message], system_prompt: str = ""
    ) -> dict[str, Any]:
        converted: list[dict[str, Any]] = []

        if system_prompt:
            converted.append({"role": "system", "content": system_prompt})

        for msg in messages:
            if msg.role == "system":
                converted.append({"role": "system", "content": msg.text})

            elif msg.role == "user":
                entry: dict[str, Any] = {"role": "user", "content": msg.text}
                if not isinstance(msg.content, str):
                    images = [b.data for b in msg.content if isinstance(b, ImageBlock)]
                    if images:
                        entry["images"] = images
                converted.append(entry)

            elif msg.role == "assistant":
                entry: dict[str, Any] = {"role": "assistant"}
                if isinstance(msg.content, str):
                    entry["content"] = msg.content
                else:
                    text_parts = [b.text for b in msg.content if isinstance(b, TextBlock)]
                    entry["content"] = "\n".join(text_parts) if text_parts else ""
                    tool_calls = [
                        {
                            "function": {
                                "name": b.name,
                                "arguments": b.arguments,
                            },
                        }
                        for b in msg.content
                        if isinstance(b, ToolUseBlock)
                    ]
                    if tool_calls:
                        entry["tool_calls"] = tool_calls
                converted.append(entry)

            elif msg.role == "tool_result":
                if isinstance(msg.content, list):
                    for block in msg.content:
                        if isinstance(block, ToolResultBlock):
                            converted.append({
                                "role": "tool",
                                "content": block.content,
                            })

        return {"messages": converted}

    def convert_response(self, response: Any) -> Message:
        message = response.message
        blocks: list[ContentBlock] = []

        if message.content:
            blocks.append(TextBlock(text=message.content))

        if hasattr(message, "tool_calls") and message.tool_calls:
            for tc in message.tool_calls:
                arguments = tc.function.arguments
                if isinstance(arguments, str):
                    arguments = json.loads(arguments)
                blocks.append(ToolUseBlock(
                    name=tc.function.name,
                    arguments=arguments,
                ))

        if len(blocks) == 1 and isinstance(blocks[0], TextBlock):
            return Message(role="assistant", content=blocks[0].text)
        return Message(role="assistant", content=blocks)

    def convert_tools(self, tools: list[ToolDef]) -> list[dict[str, Any]]:
        return [
            {
                "type": "function",
                "function": {
                    "name": t.name,
                    "description": t.description,
                    "parameters": t.parameters,
                },
            }
            for t in tools
        ]


class OllamaProvider(OllamaConverterMixin, BaseProvider):
    def __init__(
        self,
        model: str = "llama3",
        api_key: str | None = None,
        host: str | None = None,
        max_retries: int = 3,
        **kwargs: Any,
    ) -> None:
        super().__init__(model=model, api_key=api_key, **kwargs)
        self._max_retries = max_retries
        try:
            from ollama import AsyncClient
        except ImportError:
            raise ImportError("Install ollama: pip install ollama")
        client_kwargs: dict[str, Any] = {**kwargs}
        if host is not None:
            client_kwargs["host"] = host
        self._client = AsyncClient(**client_kwargs)

    async def chat(
        self,
        messages: list[Message],
        tools: list[ToolDef] | None = None,
        system_prompt: str = "",
        **kwargs: Any,
    ) -> Message:
        return await self._chat_with_retry(messages, tools, system_prompt, **kwargs)

    async def _chat_with_retry(
        self,
        messages: list[Message],
        tools: list[ToolDef] | None,
        system_prompt: str,
        **kwargs: Any,
    ) -> Message:
        retryable = get_provider_retryable_exceptions("ollama")
        # Ollama keeps no slots by session; its client takes no such field.
        kwargs.pop("session_id", None)

        @with_retry(max_retries=self._max_retries, retryable_exceptions=retryable)
        async def _call() -> Message:
            converted = self.convert_messages(messages, system_prompt)
            api_kwargs: dict[str, Any] = {
                "model": self.model,
                "messages": converted["messages"],
                **_chat_kwargs(self.model, dict(kwargs)),
            }
            if tools:
                api_kwargs["tools"] = self.convert_tools(tools)
            response = await self._client.chat(**api_kwargs)
            return self.convert_response(response)

        return await _call()

    async def stream(
        self,
        messages: list[Message],
        tools: list[ToolDef] | None = None,
        system_prompt: str = "",
        **kwargs: Any,
    ) -> AsyncIterator[ProviderStreamEvent]:
        """Stream provider events: thinking, text, tool calls, then usage.

        It used to yield bare strings, which the runner does not read: a run
        on Ollama showed an empty reply and never called a tool.
        """
        kwargs.pop("session_id", None)
        message_id = f"msg_{uuid.uuid4().hex[:24]}"
        yield ProviderMessageStarted(message_id=message_id)

        converted = self.convert_messages(messages, system_prompt)
        api_kwargs: dict[str, Any] = {
            "model": self.model,
            "messages": converted["messages"],
            "stream": True,
            **_chat_kwargs(self.model, dict(kwargs)),
        }
        if tools:
            api_kwargs["tools"] = self.convert_tools(tools)

        clock = CallClock()
        final: Any = None
        try:
            stream = await self._client.chat(**api_kwargs)
            async for chunk in stream:
                message = getattr(chunk, "message", None)
                thinking = getattr(message, "thinking", None)
                if thinking:
                    clock.token()
                    yield ProviderReasoningDelta(message_id=message_id, delta=thinking)
                content = getattr(message, "content", None)
                if content:
                    clock.token()
                    yield ProviderTextDelta(message_id=message_id, delta=content)
                for call in getattr(message, "tool_calls", None) or []:
                    arguments = call.function.arguments
                    invalid = None
                    if isinstance(arguments, str):
                        try:
                            arguments = json.loads(arguments)
                        except json.JSONDecodeError as exc:
                            arguments, invalid = {}, f"arguments are not JSON: {exc}"
                    yield ProviderToolCall(
                        message_id=message_id,
                        id=f"call_{uuid.uuid4().hex[:24]}",
                        name=call.function.name,
                        arguments=dict(arguments or {}),
                        invalid=invalid,
                    )
                if getattr(chunk, "done", False):
                    final = chunk
        except Exception as exc:
            yield ProviderError(message_id=message_id, error=str(exc))
            return

        if final is not None:
            stats = clock.usage(
                message_id,
                input_tokens=getattr(final, "prompt_eval_count", None),
                output_tokens=getattr(final, "eval_count", None),
            )
            if stats is not None:
                yield stats
        yield ProviderMessageCompleted(message_id=message_id)
