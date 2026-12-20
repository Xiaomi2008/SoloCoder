"""Gemini over plain HTTP with an API key: conversion, streaming, discovery."""

from __future__ import annotations

import json
from typing import Any

import httpx
import pytest

from openagent.core.types import ImageBlock, Message, TextBlock, ToolDef, ToolResultBlock, ToolUseBlock
from openagent.provider import gemini_rest
from openagent.provider.auth.broker import AuthBroker
from openagent.provider.catalog import ModelCatalog, _parse_listing
from openagent.provider.gemini_rest import (
    SKIP_SIGNATURE,
    GeminiRestProvider,
    convert_messages,
    convert_tools,
    thinking_config,
)
from openagent.provider.model_ref import WireAPI
from openagent.provider.registry import ProviderRegistry
from openagent.providers.events import (
    ProviderError,
    ProviderReasoningDelta,
    ProviderTextDelta,
    ProviderToolCall,
    ProviderUsage,
)


class DictStore:
    def __init__(self) -> None:
        self.data: dict[str, str] = {}

    def get_secret(self, name: str) -> str | None:
        return self.data.get(name)

    def set_secret(self, name: str, value: str) -> bool:
        self.data[name] = value
        return True

    def delete_secret(self, name: str) -> bool:
        return self.data.pop(name, None) is not None

    def quarantine_secret(self, name: str) -> str | None:
        return self.data.pop(name, None)


def _chunk(*parts: dict[str, Any], finish: str | None = None, usage: dict[str, Any] | None = None) -> dict[str, Any]:
    candidate: dict[str, Any] = {"content": {"role": "model", "parts": list(parts)}}
    if finish:
        candidate["finishReason"] = finish
    payload: dict[str, Any] = {"candidates": [candidate]}
    if usage:
        payload["usageMetadata"] = usage
    return payload


def _stream(*events: dict[str, Any]) -> httpx.Response:
    body = b"".join(f"data: {json.dumps(e)}\r\n\r\n".encode() for e in events)
    return httpx.Response(200, headers={"content-type": "text/event-stream"}, content=body)


class Backend:
    """A scripted Gemini API: one queued response per request."""

    def __init__(self, *responses: httpx.Response) -> None:
        self.responses = list(responses)
        self.requests: list[httpx.Request] = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(request)
        return self.responses.pop(0)

    def body(self, index: int = -1) -> dict[str, Any]:
        return json.loads(self.requests[index].content)


def _provider(backend: Backend, model: str = "gemini-2.5-pro", key: str | None = "AIza-test") -> GeminiRestProvider:
    return GeminiRestProvider(model, key, transport=httpx.MockTransport(backend))


async def _drain(provider: GeminiRestProvider, messages: list[Message], **kwargs: Any) -> list[Any]:
    try:
        return [e async for e in provider.stream(messages, **kwargs)]
    finally:
        await provider.close()


# ---------------------------------------------------------------- messages


def test_history_converts_with_merged_tool_results_and_images():
    call_a = ToolUseBlock(name="read", arguments={"path": "a"}, id="call_a")
    call_b = ToolUseBlock(name="read", arguments={"path": "b"}, id="call_b")
    messages = [
        Message(role="system", content="extra rules"),
        Message(role="user", content=[TextBlock(text="look"), ImageBlock(data="aGk=", mime_type="image/png")]),
        Message(role="assistant", content=[TextBlock(text="reading"), call_a, call_b]),
        Message(role="tool_result", content=[ToolResultBlock(tool_use_id="call_a", content="A")]),
        Message(role="tool_result", content=[ToolResultBlock(tool_use_id="call_b", content="no", is_error=True)]),
    ]
    contents, system = convert_messages(messages, "be brief")
    assert system == "be brief\n\nextra rules"
    assert [c["role"] for c in contents] == ["user", "model", "user"]
    assert contents[0]["parts"][1] == {"inlineData": {"mimeType": "image/png", "data": "aGk="}}
    model_parts = contents[1]["parts"]
    assert model_parts[1]["functionCall"] == {"name": "read", "args": {"path": "a"}}
    # Unknown calls: the first of the step carries the skip placeholder only.
    assert model_parts[1]["thoughtSignature"] == SKIP_SIGNATURE
    assert "thoughtSignature" not in model_parts[2]
    # Both results in one turn, named by their calls.
    assert contents[2]["parts"] == [
        {"functionResponse": {"name": "read", "response": {"output": "A"}}},
        {"functionResponse": {"name": "read", "response": {"error": "no"}}},
    ]


def test_tools_keep_their_json_schema():
    schema = {"type": "object", "properties": {"x": {"type": "string"}}, "additionalProperties": False}
    tools = convert_tools([ToolDef(name="t", description="d", parameters=schema)])
    assert tools == [{"functionDeclarations": [{"name": "t", "description": "d", "parametersJsonSchema": schema}]}]


def test_effort_maps_to_a_level_or_a_budget():
    assert thinking_config("gemini-3.1-pro-preview", "low")["thinkingLevel"] == "low"
    assert thinking_config("gemini-3.1-pro-preview", "xhigh")["thinkingLevel"] == "high"
    assert thinking_config("gemini-2.5-flash", "none") == {"includeThoughts": False, "thinkingBudget": 0}
    assert thinking_config("gemini-2.5-pro", "none")["thinkingBudget"] == 128
    assert thinking_config("gemini-2.5-pro", None) == {"includeThoughts": True}


# ---------------------------------------------------------------- provider


async def test_a_streamed_reply_yields_thoughts_text_calls_and_usage():
    backend = Backend(_stream(
        _chunk({"text": "planning", "thought": True}),
        _chunk({"text": "Hello"}),
        _chunk({"functionCall": {"name": "read", "args": {"path": "x"}}, "thoughtSignature": "SIG"},
               finish="STOP",
               usage={"promptTokenCount": 10, "candidatesTokenCount": 5, "thoughtsTokenCount": 3}),
    ))
    provider = _provider(backend, "gemini-3.1-pro-preview")
    tool = ToolDef(name="read", description="read", parameters={"type": "object", "properties": {}})
    events = [e async for e in provider.stream([Message(role="user", content="hi")], tools=[tool],
                                               system_prompt="sys", reasoning_effort="high",
                                               session_id="sess-1")]

    assert [e.delta for e in events if isinstance(e, ProviderReasoningDelta)] == ["planning"]
    assert [e.delta for e in events if isinstance(e, ProviderTextDelta)] == ["Hello"]
    call = next(e for e in events if isinstance(e, ProviderToolCall))
    assert (call.name, call.arguments) == ("read", {"path": "x"})
    usage = next(e for e in events if isinstance(e, ProviderUsage))
    assert (usage.input_tokens, usage.output_tokens) == (10, 8)

    request = backend.requests[0]
    assert request.url.path == "/v1beta/models/gemini-3.1-pro-preview:streamGenerateContent"
    assert request.url.params["alt"] == "sse"
    # The key goes in its header, never in the URL.
    assert request.headers["x-goog-api-key"] == "AIza-test"
    assert "key" not in request.url.params
    body = backend.body()
    # The runner's session id is not a Gemini field; sending it is a 400.
    assert set(body) == {"contents", "generationConfig", "systemInstruction", "tools"}
    assert body["systemInstruction"] == {"parts": [{"text": "sys"}]}
    assert body["generationConfig"]["thinkingConfig"]["thinkingLevel"] == "high"
    assert body["tools"][0]["functionDeclarations"][0]["name"] == "read"

    # The next turn sends the call back with the signature Gemini gave it.
    backend.responses.append(_stream(_chunk({"text": "done"}, finish="STOP")))
    history = [
        Message(role="user", content="hi"),
        Message(role="assistant", content=[ToolUseBlock(name="read", arguments={"path": "x"}, id=call.id)]),
        Message(role="tool_result", content=[ToolResultBlock(tool_use_id=call.id, content="data", tool_name="read")]),
    ]
    await _drain(provider, history)
    assert backend.body()["contents"][1]["parts"][0]["thoughtSignature"] == "SIG"


async def test_a_spent_quota_is_reported_in_googles_words_without_waiting():
    backend = Backend(httpx.Response(429, json={"error": {
        "code": 429, "status": "RESOURCE_EXHAUSTED",
        "message": "You exceeded your current quota.",
        "details": [{"@type": "type.googleapis.com/google.rpc.RetryInfo", "retryDelay": "3600s"}],
    }}))
    events = await _drain(_provider(backend), [Message(role="user", content="hi")])
    error = next(e for e in events if isinstance(e, ProviderError))
    assert "exceeded your current quota" in error.error
    assert "RESOURCE_EXHAUSTED" in error.error
    assert len(backend.requests) == 1


async def test_a_short_rate_limit_is_waited_out(monkeypatch):
    async def no_sleep(_: float) -> None:
        return None

    monkeypatch.setattr(gemini_rest.asyncio, "sleep", no_sleep)
    backend = Backend(
        httpx.Response(429, json={"error": {"code": 429, "details": [
            {"@type": "type.googleapis.com/google.rpc.RetryInfo", "retryDelay": "1.5s"}]}}),
        _stream(_chunk({"text": "ok"}, finish="STOP")),
    )
    events = await _drain(_provider(backend), [Message(role="user", content="hi")])
    assert [e.delta for e in events if isinstance(e, ProviderTextDelta)] == ["ok"]


async def test_a_bad_key_is_reported_and_no_key_is_never_sent():
    backend = Backend(httpx.Response(400, json={"error": {
        "code": 400, "status": "INVALID_ARGUMENT", "message": "API key not valid. Please pass a valid API key."}}))
    events = await _drain(_provider(backend), [Message(role="user", content="hi")])
    assert "API key not valid" in next(e for e in events if isinstance(e, ProviderError)).error

    empty = Backend()
    events = await _drain(_provider(empty, key=None), [Message(role="user", content="hi")])
    assert "no Gemini API key" in next(e for e in events if isinstance(e, ProviderError)).error
    assert empty.requests == []


async def test_an_empty_reply_with_a_reason_is_an_error():
    backend = Backend(_stream(_chunk(finish="MALFORMED_FUNCTION_CALL")))
    events = await _drain(_provider(backend), [Message(role="user", content="hi")])
    assert "MALFORMED_FUNCTION_CALL" in next(e for e in events if isinstance(e, ProviderError)).error


async def test_chat_collects_the_stream():
    backend = Backend(_stream(_chunk({"text": "Hel"}), _chunk({"text": "lo"}, finish="STOP")))
    provider = _provider(backend)
    try:
        reply = await provider.chat([Message(role="user", content="hi")])
    finally:
        await provider.close()
    assert reply.text == "Hello"


# --------------------------------------------------------- registry, catalog


LISTING = {"models": [
    {"name": "models/gemini-2.5-pro", "displayName": "Gemini 2.5 Pro", "inputTokenLimit": 1048576,
     "outputTokenLimit": 65536, "supportedGenerationMethods": ["generateContent", "countTokens"], "thinking": True},
    {"name": "models/gemini-3-flash-preview", "inputTokenLimit": 1048576, "outputTokenLimit": 65536,
     "supportedGenerationMethods": ["generateContent"], "thinking": True},
    {"name": "models/gemini-embedding-001", "supportedGenerationMethods": ["embedContent"]},
    {"name": "models/gemini-2.5-flash-preview-tts", "supportedGenerationMethods": ["generateContent"]},
    {"name": "models/gemma-3-27b-it", "supportedGenerationMethods": ["generateContent"]},
]}


def test_the_listing_keeps_the_chat_models():
    models = _parse_listing(WireAPI.GEMINI, LISTING)
    assert [m.model for m in models] == ["gemini-2.5-pro", "gemini-3-flash-preview"]
    assert models[0].caps.reasoning and models[0].caps.tools and models[0].caps.vision
    assert models[0].caps.context_window == 1048576


def test_a_gemini_key_builds_the_rest_adapter():
    broker = AuthBroker(store=DictStore(), env={"GEMINI_API_KEY": "AIza-env"})
    registry = ProviderRegistry(broker=broker)
    provider = registry.build(registry.ref("gemini"))
    assert isinstance(provider, GeminiRestProvider)
    assert provider.api_key == "AIza-env"


async def test_discovery_lists_what_the_key_may_call(monkeypatch):
    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(200, json=LISTING)

    real = httpx.AsyncClient
    monkeypatch.setattr(
        "openagent.provider.catalog.httpx.AsyncClient",
        lambda *a, **kw: real(*a, **{**kw, "transport": httpx.MockTransport(handler)}),
    )
    broker = AuthBroker(store=DictStore(), env={})
    broker.save_api_key("gemini", "AIza-stored")
    catalog = ModelCatalog(ProviderRegistry(broker=broker, endpoints=[ProviderRegistry().endpoint("gemini")]))

    found = await catalog.discover()
    assert [r.model for r in found["gemini"]] == ["gemini-2.5-pro", "gemini-3-flash-preview"]
    assert seen[0].headers["x-goog-api-key"] == "AIza-stored"
    assert "authorization" not in seen[0].headers


async def test_no_key_means_no_discovery_call(monkeypatch):
    def fail(*args: Any, **kwargs: Any) -> None:
        raise AssertionError("discovery must not call Google without a key")

    monkeypatch.setattr("openagent.provider.catalog.httpx.AsyncClient", fail)
    broker = AuthBroker(store=DictStore(), env={})
    catalog = ModelCatalog(ProviderRegistry(broker=broker, endpoints=[ProviderRegistry().endpoint("gemini")]))
    assert await catalog.discover() == {}
