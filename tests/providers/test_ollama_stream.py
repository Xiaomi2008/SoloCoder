"""Ollama: the runner's kwargs fit its client, and the stream speaks events."""

from __future__ import annotations

from types import SimpleNamespace as NS
from typing import Any

from openagent.core.types import Message
from openagent.provider.ollama import OllamaProvider, _chat_kwargs
from openagent.providers.events import (
    ProviderError,
    ProviderMessageCompleted,
    ProviderReasoningDelta,
    ProviderTextDelta,
    ProviderToolCall,
    ProviderUsage,
)


class FakeClient:
    """Ollama's AsyncClient.chat, keyword-only like the real one."""

    def __init__(self, chunks: list[Any]) -> None:
        self.chunks = chunks
        self.calls: list[dict[str, Any]] = []

    async def chat(self, model: str = "", messages: Any = None, *, tools: Any = None, stream: bool = False,
                   think: Any = None, format: Any = None, options: Any = None, keep_alive: Any = None) -> Any:
        self.calls.append({"model": model, "think": think, "options": options, "tools": tools})

        async def gen():
            for chunk in self.chunks:
                yield chunk

        return gen()


def _provider(model: str, chunks: list[Any]) -> OllamaProvider:
    provider = OllamaProvider.__new__(OllamaProvider)
    provider.model = model
    provider.api_key = None
    provider._max_retries = 0
    provider._client = FakeClient(chunks)
    return provider


def test_effort_becomes_think_and_sampling_goes_under_options():
    kwargs = {"reasoning_effort": "high", "max_tokens": 512, "temperature": 0.2}
    assert _chat_kwargs("qwen3-coder:30b", kwargs) == {
        "think": True, "options": {"num_predict": 512, "temperature": 0.2},
    }
    assert kwargs == {}
    assert _chat_kwargs("qwen3:8b", {"reasoning_effort": "none"}) == {"think": False}
    assert _chat_kwargs("gpt-oss:20b", {"reasoning_effort": "xhigh"}) == {"think": "high"}


async def test_the_stream_yields_events_the_runner_reads():
    chunks = [
        NS(message=NS(thinking="hmm", content="", tool_calls=None), done=False),
        NS(message=NS(thinking=None, content="Hi", tool_calls=None), done=False),
        NS(message=NS(thinking=None, content="", tool_calls=[
            NS(function=NS(name="read", arguments={"path": "x"}))]), done=False),
        NS(message=NS(thinking=None, content="", tool_calls=None), done=True,
           prompt_eval_count=12, eval_count=7),
    ]
    provider = _provider("qwen3-coder:30b", chunks)
    events = [e async for e in provider.stream(
        [Message(role="user", content="hi")], reasoning_effort="high", session_id="s")]

    assert [e.delta for e in events if isinstance(e, ProviderReasoningDelta)] == ["hmm"]
    assert [e.delta for e in events if isinstance(e, ProviderTextDelta)] == ["Hi"]
    call = next(e for e in events if isinstance(e, ProviderToolCall))
    assert (call.name, call.arguments) == ("read", {"path": "x"})
    usage = next(e for e in events if isinstance(e, ProviderUsage))
    assert (usage.input_tokens, usage.output_tokens) == (12, 7)
    assert isinstance(events[-1], ProviderMessageCompleted)
    assert provider._client.calls[0]["think"] is True


async def test_a_refused_connection_is_an_error_event():
    provider = _provider("qwen3-coder:30b", [])

    async def refuse(**kwargs: Any) -> Any:
        raise ConnectionError("Failed to connect to Ollama")

    provider._client.chat = refuse
    events = [e async for e in provider.stream([Message(role="user", content="hi")])]
    assert "Failed to connect" in next(e for e in events if isinstance(e, ProviderError)).error
