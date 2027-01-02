from __future__ import annotations

import pytest

from openagent.pilot.commands import BadCommand, instant, parse
from openagent.pilot.safety import check


@pytest.mark.parametrize(
    ("line", "shown", "points"),
    [
        ('click 943 274 "Save button"', 'click "Save button"', ((943, 274),)),
        ('click {"label": "Save \\"as\\" 2", "point_2d": [943, 274]}', 'click "Save "as" 2"', ((943, 274),)),
        ('click {"label": "report 3.pdf", "point_2d": [412, 607]} x2', 'double-click "report 3.pdf"', ((412, 607),)),
        ('click {"point_2d": [0.5, 0.25], "label": "x"} right', 'right-click "x"', ((500, 250),)),
        ('drag {"label": "a", "point_2d": [1, 2], "to": [3, 4]}', 'drag "a"', ((1, 2), (3, 4))),
        ("click [943, 320]", "click this point", ((943, 320),)),
        ('click 40 60 x2 "report.pdf"', 'double-click "report.pdf"', ((40, 60),)),
        ('double 40 60 "a 2 b"', 'double-click "a 2 b"', ((40, 60),)),
        ('- click 40 60 right "file"', 'right-click "file"', ((40, 60),)),
        ('drag 1 2 3 4 "file"', 'drag "file"', ((1, 2), (3, 4))),
        ("scroll 500 500 down 5", "scroll down", ((500, 500),)),
        ("scroll up", "scroll up", ((500, 500),)),
        ("press Cmd + L", "press cmd+l", ()),
        ('done ""', "done", ()),
    ],
)
def test_lines(line, shown, points):
    command = parse(line)
    assert (str(command), command.points) == (shown, points)


def test_text_keeps_its_quotes_and_line_ends():
    assert parse(r'type "say \"hi\"\n你好"').text == 'say "hi"\n你好'
    assert parse('type "cut off').text == "cut off"
    assert parse("say 好的").text == "好的"


@pytest.mark.parametrize("line", ["943, 320", "click Save", "click 1200 5", "I will click the button", "scroll 5 5", 'type 5 5 "x"', "press"])
def test_what_is_not_a_command(line):
    with pytest.raises(BadCommand):
        parse(line)
    assert parse("```") is None


@pytest.mark.parametrize(
    ("said", "shown"),
    [
        ("Scroll down.", "scroll down"), ("往下滚一下", "scroll down"), ("向上滑动", "scroll up"), ("next tab", "press ctrl+tab"),
        ("Open Safari", 'open "safari"'), ("打开备忘录。", 'open "备忘录"'), ("please open the Notes app", 'open "notes"'),
    ],
)
def test_requests_that_need_no_model(said, shown):
    assert str(instant(said)) == shown


@pytest.mark.parametrize("said", ["scroll down to the comments", "open Notes and write hello", "打开设置然后关掉声音", "don't scroll down", "open the file in Finder"])
def test_requests_that_do(said):
    assert instant(said) is None


def judge(line, *, element=None, window=None, front=None):
    return check(parse(line), element=element or {}, window=window or {}, front=front or {}, host_pid=7).kind


def button(name, role="AXButton"):
    return {"label": name, "role": role}


def test_what_cannot_be_undone_is_asked_about():
    assert judge('click 1 1 "OK"', element=button("Send")) == "ask"  # whatever the model calls it
    assert judge('click 1 1 "发送"') == "ask"  # a page that names nothing
    assert judge('click 1 1 "Place order"', element=button("", "AXGroup")) == "ask"
    assert judge('press "cmd+shift+delete"') == "ask"
    assert judge("press shift+command+delete") == "ask"
    assert judge("press return", front={"app": "Messages", "bundle": "com.apple.MobileSMS"}) == "ask"
    assert judge("press return", front={"app": "Google Chrome", "title": "WhatsApp"}) == "ask"
    assert judge("press return", front={"app": "Safari", "title": "Checkout - Example Shop"}) == "ask"
    assert judge('type "ls"', front={"bundle": "com.mitchellh.ghostty"}) == "ask"
    assert judge(r'type "rm -rf x\n"', front={"bundle": "com.apple.Terminal"}) == "ask"


def test_the_rest_is_not():
    assert judge('click 1 1 "Sent"', element=button("Sent", "AXStaticText")) == "go"
    assert judge('click 1 1 "Sent folder"') == "go"
    assert judge('click 1 1 "Trash"', element=button("Delete me", "AXRow")) == "go"
    assert judge('click 1 1 "the story"', element=button("How to delete your account in ten steps", "AXLink")) == "go"
    assert judge('click 1 1 "Reply"', element=button("Reply")) == "go"
    assert judge("press return", front={"app": "Safari", "title": "Google"}) == "go"
    assert judge('type "rm -rf x"', front={"bundle": "com.apple.TextEdit"}) == "go"


def test_what_is_never_done():
    assert judge('click 1 1 "Approve"', window={"pid": 7, "app": "SoloCoder"}) == "never"
    assert judge('click 1 1 "Allow"', window={"pid": 9, "app": "UserNotificationCenter"}) == "never"
    assert judge('click 1 1 "the switch"', window={"bundle": "com.apple.systempreferences", "title": "Privacy & Security"}) == "never"
    assert judge('click 1 1 "the switch"', window={"bundle": "com.apple.systempreferences", "title": "Sound"}) == "go"
    assert judge('type "hunter2"', element={"secure": True}) == "never"
