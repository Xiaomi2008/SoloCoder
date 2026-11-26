"""Clearing old tool outputs: the step before a summary, with recall."""

from __future__ import annotations

from openagent.core.session import Session
from openagent.core.tool import ToolContext, tool
from openagent.core.types import Message, ToolResultBlock, ToolUseBlock
from openagent.runtime.clearing import (
    CLEARED_PREFIX,
    CUT_PREFIX,
    MAX_RESULT_CHARS,
    clear_old_tool_outputs,
    cut_long_output,
)
from openagent.runtime.runner import AgentRunner
from openagent.tools.recall import recall_output
from tests.support.streaming_provider import ScriptedStreamProvider, text_turn, tool_turn


def tool_run(steps: int = 20, output: str = "line of output\n" * 150, name: str = "bash") -> list[Message]:
    session = Session()
    session.add_message(Message(role="user", content="fix the failing test"))
    for i in range(steps):
        session.add_message(
            Message(role="assistant", content=[ToolUseBlock(id=f"call_{i}", name=name, arguments={"cmd": f"step {i}"})])
        )
        session.add_tool_results([ToolResultBlock(tool_use_id=f"call_{i}", tool_name=name, content=f"result {i}\n{output}")])
    return session.messages


def results(messages: list[Message]) -> list[ToolResultBlock]:
    return [b for m in messages if isinstance(m.content, list) for b in m.content if isinstance(b, ToolResultBlock)]


def test_old_outputs_are_cleared_oldest_first_until_the_target():
    messages = tool_run()
    # Above the floor (the protected tail plus every stub) under both counters:
    # ~2,900 tokens by the 4-characters estimate, ~3,050 by tiktoken.
    clearing = clear_old_tool_outputs(messages, target_tokens=4000, keep_tokens=500)

    blocks = results(clearing.messages)
    cleared = [b.content.startswith(CLEARED_PREFIX) for b in blocks]
    assert clearing.tokens_after <= 4000 < clearing.tokens_before
    # Oldest first: everything cleared comes before everything kept.
    assert cleared == sorted(cleared, reverse=True)
    assert cleared[0] and not cleared[-1]


def test_the_original_history_is_not_changed():
    messages = tool_run()
    clear_old_tool_outputs(messages, target_tokens=1000, keep_tokens=500)
    assert not any(b.content.startswith(CLEARED_PREFIX) for b in results(messages))


def test_the_last_three_steps_are_never_cleared():
    messages = tool_run()
    clearing = clear_old_tool_outputs(messages, target_tokens=1, keep_tokens=0)
    assert [b.content.startswith(CLEARED_PREFIX) for b in results(clearing.messages)][-3:] == [False] * 3


def test_small_results_and_state_tools_are_kept():
    small = clear_old_tool_outputs(tool_run(output="ok"), target_tokens=1, keep_tokens=0)
    todos = clear_old_tool_outputs(tool_run(name="todo_list"), target_tokens=1, keep_tokens=0)
    assert small.cleared == 0
    assert todos.cleared == 0


def test_the_placeholder_says_what_ran_and_how_to_get_it_back():
    clearing = clear_old_tool_outputs(tool_run(), target_tokens=3000, keep_tokens=500, outputs_dir="/tmp/x")
    placeholder = results(clearing.messages)[0].content
    assert 'bash {"cmd": "step 0"}' in placeholder
    assert 'first line: "result 0"' in placeholder
    assert 'recall_output("call_0")' in placeholder


def test_large_old_tool_inputs_are_shortened():
    session = Session()
    session.add_message(Message(role="user", content="write it"))
    body = "def f():\n    return 1\n" * 400
    session.add_message(Message(role="assistant", content=[ToolUseBlock(id="w1", name="write", arguments={"path": "a.py", "content": body})]))
    session.add_tool_results([ToolResultBlock(tool_use_id="w1", tool_name="write", content="saved")])
    for message in tool_run(steps=4, output="x\n"):
        session.add_message(message)

    clearing = clear_old_tool_outputs(session.messages, target_tokens=1, keep_tokens=0, outputs_dir="/tmp/x")

    call = clearing.messages[1].content[0]
    assert call.arguments["path"] == "a.py"
    assert 'recall_output("w1.content")' in call.arguments["content"]
    assert ("w1.content", body) in clearing.saves


def test_a_cleared_output_can_be_recalled(tmp_path):
    clearing = clear_old_tool_outputs(tool_run(), target_tokens=3000, keep_tokens=500, outputs_dir=tmp_path)
    clearing.write(tmp_path)
    context = ToolContext(outputs_dir=str(tmp_path))

    whole = recall_output("call_0", max_lines=1000, tool_context=context)
    assert whole.startswith("result 0\nline of output")
    part = recall_output("call_0", start_line=2, max_lines=2, tool_context=context)
    assert part.startswith("line of output\nline of output\n[lines 2-3 of")


def test_recall_refuses_what_is_not_there(tmp_path):
    context = ToolContext(outputs_dir=str(tmp_path))
    assert recall_output("nope", tool_context=context).startswith("Error")
    assert recall_output("../../etc/passwd", tool_context=context).startswith("Error")
    assert recall_output("call_0", tool_context=ToolContext()).startswith("Error")


async def test_the_runner_clears_instead_of_summarising_when_that_is_enough(tmp_path):
    session = Session()
    for message in tool_run(steps=30):
        session.add_message(message)

    class NoSummary(ScriptedStreamProvider):
        async def chat(self, *args, **kwargs):
            raise AssertionError("clearing was enough; no summary call")

    runner = AgentRunner(
        NoSummary([text_turn("done")]),
        session=session,
        context_window=12000,
        tool_context=ToolContext(outputs_dir=str(tmp_path)),
    )
    events = [e async for e in runner.stream("go on")]

    done = [e for e in events if e.type == "context_compaction_completed"]
    assert done and done[0].reason.startswith("cleared ")
    assert any(tmp_path.iterdir())
    assert events[-1].type == "run_completed"


async def test_when_clearing_is_not_enough_the_summary_sees_the_original_outputs():
    session = Session()
    for message in tool_run(steps=30):
        session.add_message(message)
    # The person's own long messages: clearing tool output cannot fit these.
    for _ in range(3):
        session.add_message(Message(role="user", content="background " * 3000))
        session.add_message(Message(role="assistant", content="noted"))

    seen: list[list[Message]] = []

    class Summariser(ScriptedStreamProvider):
        async def chat(self, messages, *args, **kwargs):
            seen.append(list(messages))
            return Message(role="assistant", content="the summary")

    runner = AgentRunner(Summariser([text_turn("done")]), session=session, context_window=12000)
    events = [e async for e in runner.stream("go on")]

    assert seen, "the summary ran"
    assert not any(b.content.startswith(CLEARED_PREFIX) for b in results(seen[0]))
    assert [e.type for e in events].count("context_compaction_started") == 1


def listing(n: int = 60_000) -> str:
    return "\n".join(f"Actor/ActorLink/entry_{i:06d}.bxml" for i in range(n))


def test_a_long_result_keeps_its_start_and_end_and_says_how_to_read_the_rest(tmp_path):
    text = listing()
    block = ToolResultBlock(tool_use_id="call_7", tool_name="bash", content=text)

    assert cut_long_output(block, tmp_path)

    assert len(block.content) < MAX_RESULT_CHARS + 300
    assert block.content.startswith("Actor/ActorLink/entry_000000.bxml\n")
    assert block.content.endswith("entry_059999.bxml")
    note = next(line for line in block.content.splitlines() if line.startswith(CUT_PREFIX))
    first = len(block.content.split(CUT_PREFIX)[0].splitlines()) + 1
    assert f'recall_output("call_7.full", start_line={first})' in note
    # The missing lines come back from the saved whole.
    context = ToolContext(outputs_dir=str(tmp_path))
    part = recall_output("call_7.full", start_line=first, max_lines=1, tool_context=context)
    assert part.startswith(f"Actor/ActorLink/entry_{first - 1:06d}.bxml")


def test_a_result_under_the_limit_is_left_alone(tmp_path):
    block = ToolResultBlock(tool_use_id="call_1", tool_name="bash", content="ok\n" * 100)
    assert not cut_long_output(block, tmp_path)
    assert block.content == "ok\n" * 100
    assert not any(tmp_path.iterdir())


def test_one_long_line_is_cut_by_characters_and_without_a_folder_says_to_rerun():
    block = ToolResultBlock(tool_use_id="call_2", tool_name="bash", content="x" * 200_000)
    assert cut_long_output(block, None)
    assert len(block.content) < MAX_RESULT_CHARS + 300
    assert "rerun the command narrower" in block.content


async def test_the_runner_cuts_a_long_result_before_the_history_and_the_client_see_it(tmp_path):
    @tool
    def big() -> str:
        """Print a long listing."""
        return listing()

    session = Session()
    runner = AgentRunner(
        ScriptedStreamProvider([tool_turn("big", {}, id="call_big"), text_turn("done")]),
        session=session,
        tools=[big],
        tool_context=ToolContext(outputs_dir=str(tmp_path)),
    )
    events = [e async for e in runner.stream("list it")]

    done = next(e for e in events if e.type == "tool_call_completed")
    assert CUT_PREFIX in done.result and len(done.result) < MAX_RESULT_CHARS + 300
    assert all(len(b.content) < MAX_RESULT_CHARS + 300 for b in results(session.messages))
    assert (tmp_path / "call_big.full.txt").read_text() == listing()


async def test_a_session_already_holding_a_result_larger_than_the_window_recovers(tmp_path):
    # The latest step, which clearing never touches, holds 2 MB: before the cut,
    # every request of this session failed and /compact could not shrink it.
    session = Session()
    session.add_message(Message(role="user", content="how is it going?"))
    session.add_message(
        Message(role="assistant", content=[ToolUseBlock(id="call_huge", name="bash", arguments={"command": "ls -R"})])
    )
    session.add_tool_results([ToolResultBlock(tool_use_id="call_huge", tool_name="bash", content=listing(60_000))])

    class NoSummary(ScriptedStreamProvider):
        async def chat(self, *args, **kwargs):
            raise AssertionError("the cut was enough; no summary call")

    provider = NoSummary([text_turn("carrying on")])
    runner = AgentRunner(provider, session=session, context_window=262_144,
                         tool_context=ToolContext(outputs_dir=str(tmp_path)))
    events = [e async for e in runner.stream("go on")]

    done = [e for e in events if e.type == "context_compaction_completed"]
    assert done and done[0].reason.startswith("cut 1 long tool output")
    sent = provider.calls[0]["messages"]
    assert all(len(b.content) < MAX_RESULT_CHARS + 300 for b in results(sent))
    assert events[-1].type == "run_completed"
