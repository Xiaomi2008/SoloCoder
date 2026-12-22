from __future__ import annotations

import numpy as np
import pytest

from voice_server.protocol import (detect_language, float_to_pcm16, pcm16_to_float, split_language_tags,
                                   stt_language, tts_language)


@pytest.mark.parametrize("text, lang", [
    ("The tests passed.", "en"),
    ("好的，我来看一下服务器的代码。", "zh"),
    ("我已经修改了 server.py，要不要我提交一下，然后开一个 pull request？", "zh"),
    ("Open handler.py and 看看", "en"),
    ("", "en"),
])
def test_detect_language_lets_english_terms_stay_inside_chinese(text, lang):
    assert detect_language(text) == lang


def test_split_language_tags_takes_the_last_tag():
    assert split_language_tags("好的。 <zh-CN>") == ("好的。", "zh")
    assert split_language_tags("Hi. <en-US> Then 你好 <zh-CN>") == ("Hi. Then 你好", "zh")
    assert split_language_tags("no tag") == ("no tag", None)


def test_stt_language_maps_and_rejects():
    assert stt_language(None) == "auto"
    assert stt_language("ZH") == "zh-CN"
    assert stt_language("en") == "en-US"
    with pytest.raises(ValueError):
        stt_language("fr")


def test_tts_language_auto_follows_the_text():
    assert tts_language("auto", "你好") == "Chinese"
    assert tts_language(None, "hello") == "English"
    assert tts_language("en", "你好") == "English"
    with pytest.raises(ValueError):
        tts_language("de", "hallo")


def test_pcm_round_trip_and_clipping():
    x = np.array([0.0, 0.5, -0.5, 1.5, -2.0], np.float32)
    back = pcm16_to_float(float_to_pcm16(x))
    np.testing.assert_allclose(back, [0.0, 0.5, -0.5, 1.0, -1.0], atol=1e-4)
    assert len(pcm16_to_float(b"\x00\x01\x02")) == 1  # odd trailing byte dropped
