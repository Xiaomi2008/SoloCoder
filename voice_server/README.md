# voice_server: SoloCoder's speech server

Streaming speech-to-text and text-to-speech over WebSockets, for voice mode. It runs on the
GPU machine next to the LLM server (Basalt) and handles only audio: the agent, its tools
and the conversation stay in SoloCoder on the Mac.

| | Model | Where | Measured on TaoPC |
|---|---|---|---|
| Speech to text | `Qwen/Qwen3-ASR-0.6B-hf` (Chinese, English, both in one sentence, and 28 more), told which words to expect | the GPU | the turn so far every 350 ms, 60-110 ms each; first words 0.26 s into a turn |
| Text to speech | `Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice` via faster-qwen3-tts (CUDA graphs) | the same GPU (the RTX 4080) | first audio 55-90 ms; 250-470 ms while Basalt generates on the same card |

Speech is made at temperature 0.6 with a style instruction ("calm, warm, natural
conversational tone"), in chunks of 4 codec steps (333 ms). At the library's 0.9 and
with no style, every sentence of a reply came out in a tone of its own; the Mac app
also sends a reply in a few large pieces, not a sentence at a time. Change them with
`--tts-temperature`, `--tts-style` (`''` for none) and `--tts-chunk-size`.
| Turn taking | Silero VAD v6 (ONNX, numpy) and pipecat's Smart Turn v3.2 (ONNX) | CPU | VAD 0.1 ms per 32 ms frame; Smart Turn ~35 ms per pause |

Both models together take 4.2 GB of the GPU.

It was `nvidia/nemotron-3.5-asr-streaming-0.6b` (still there: `--stt-model`), which wrote nothing
or nonsense for short phrases and for Chinese with English terms in it. The same synthetic
recordings through `/v1/listen`, word for word right: short phrases 26 of 48 against Qwen's 42,
sentences about code 4 of 32 against 19. `--stt-model Qwen/Qwen3-ASR-1.7B-hf` did no better on
those and takes 2.4 GB more.

## Running it

```sh
# on the GPU machine, in a folder holding voice_server/
UV=/path/to/uv voice_server/deploy/install.sh     # .venv: torch cu128 + voice_server/requirements.txt
voice_server/deploy/start-voice-server.sh         # port 8160, GPU 1, key ~/.config/xolotl/api-key
curl localhost:8160/healthz                        # {"ok": true}
```

`start-voice-server.sh` takes `VOICE_GPU`, `VOICE_PORT` and `VOICE_KEY_FILE`, and does nothing if
the server is already up. `python -m voice_server --help` lists the model options; `--fake`
serves a tone and an echo instead of models, for working on a client anywhere.

On TaoPC the server lives in `~/Projects/solocoder-voice/` (a copy of this folder: update it with
`rsync -a --delete --exclude __pycache__ voice_server TaoPC:Projects/solocoder-voice/` and restart),
logs to `voice-server.log` there, and starts at boot from a crontab `@reboot` line 30 s after Basalt.

### Sharing the GPU with Basalt

Basalt fills every card it uses up to its reserve. Its config (`basalt-all-main.json`) sets
`"peer-reserve-mib": 5000` in `engine`, so the 4080 (Basalt's peer card) keeps room for
the speech models (4.0 GB) whichever of the two starts first. `vram-reserve-mib` is the main card's
reserve and is not the one to raise. Giving the 4080 8 GB cost Basalt about 5% decode speed.

Check from another machine (sends a WAV at real-time pace and speaks a sentence):

```sh
uv run --with websockets python -m voice_server.check --url ws://<host>:8160 \
    --api-key-file <key file> --wav hello.wav --say "你好，我是 SoloCoder。" --out reply.wav
```

## Live mode

`voice_server/live/` is a second server, for SoloCoder's live mode: MiniCPM-o 5.5 hears, sees the screen
and speaks at once, on [llama.cpp-omni](https://github.com/OpenBMB/llama.cpp-omni). It does not
work the Mac itself: pointing at 52 things on a screen it was right 11 times, Qwen4-35B-A3B 52
times. So it hands requests over, and SoloCoder's pilot does them.

```sh
# LIVE_HOME (default /data/minicpm-o) holds:
#   llama.cpp-omni/   with deploy/minicpm-o.patch applied (made on de250a9), built with CUDA
#   gguf/             MiniCPM-o-5_5-Q4_K_M.gguf with audio/ vision/ tts/ token2wav-gguf/ beside it
#   voice.wav         16 kHz mono, 5-10 s: the voice it speaks with
#   hello.wav         16 kHz mono, "Hi there, can you hear me?": a session's unheard first words
voice_server/deploy/start-live-server.sh          # port 8170, the speech server's .venv and key
voice_server/deploy/stop-live-server.sh
```

* **Memory.** Nothing until someone talks. Then it waits for Basalt to finish its answer, unloads
  Basalt's model, starts the engine over both cards (15.1 GB on the 5090, 8.5 GB on the 4080), and
  Basalt loads its model again into what is left, because it sizes a model to the free memory.
  90 s after the talk the engine stops and that smaller load is unloaded, once Basalt has had no request for a minute. Ready in 8 s from
  nothing, 4 s when the engine is still up. One talk at a time; 15 minutes without a word end it.
* **The log** has no words of the talk. The engine's own output does, and is thrown away unless the
  server is started with `LIVE_ENGINE_LOG=1`.
* **The patch** lets a talk with tools go on: without it the context is full after about 95 s.
* **`hello.wav`**: a session's first words now and then made it act on what was on the screen.

`/v1/live` (key as below). Client: `{"type": "start", "picture": <base64 JPEG>}` (no picture: it only
listens; `"hands": "phone"`: it hands over searches and what a phone can do, with
`phone-hands.md` for its instructions; `false`: it only talks and looks, `phone.md`), binary 16 kHz PCM as it comes, `{"type": "picture", "jpeg": ...}` for a new picture,
`{"type": "tell", "text": ...}` for words it should say, `{"type": "stop"}`. Server:

| Message | |
|---|---|
| `{"type": "loading", "what": ...}` | before `ready`, more than once |
| `{"type": "ready", "pictures": true}` | it listens; again if a session had to be begun anew |
| `{"type": "say", "text": ...}`, binary 24 kHz PCM | its words and voice, a second at a time |
| `{"type": "said"}` | it has finished speaking |
| `{"type": "do", "cmd": "new"\|"also"\|"replace"\|"stop", "task": ...}` | a request for the pilot |
| `{"type": "closed", "message": ...}` | it is over, and why |

`GET /v1/live/status`: `{"engine": "up", "talking": true}`. A second client is closed with 1013.

## Protocol

Every route but `/healthz` needs `Authorization: Bearer <key>` (WebSockets close with 1008
without it). JSON messages are text frames; audio is binary frames of 16-bit little-endian
mono PCM. Errors are `{"type": "error", "message": ...}` and leave the socket open.

`GET /v1/status` gives both models, devices, sample rates, the voices and the languages.

The Mac app is the client: Settings → Voice mode takes this server's address
(`host` or `host:8160`) and key, and the composer's mic button starts it. See
[`macapp/README.md`](../macapp/README.md#voice-mode).

### `/v1/listen`: continuous listening (what voice mode uses)

The client streams its microphone (16 kHz PCM, echo-cancelled) the whole time voice mode is
on; the server finds the turns.

| Client sends | Server answers |
|---|---|
| `{"type": "start", "language": "auto" \| "en" \| "zh", ...settings}` | `{"type": "ready", "language", "context": true, "settings"}` |
| binary audio, continuously | `{"type": "speech_started", "turn"}` once speech has lasted `start_ms`; then `{"type": "partial", "turn", "text"}` as it grows |
| | `{"type": "final", "turn", "text", "language", "audio_ms", "ended_by", "turn_probability"?, "finalize_ms"}` when the turn is over, or `{"type": "discarded", "turn", "reason"}` for a turn with no words |
| `{"type": "context", "text"}`: words to expect, best as `Vocabulary: a, b, c.` (given sentences, the model recites them for sounds it cannot make out), at most 1000 characters (also a field of `start`, and of `/v1/stt`'s) | nothing; the next turn is recognised with it |
| `{"type": "flush"}` (e.g. a push-to-talk key released) | ends the current turn now: its `final` has `ended_by: "client"` |
| `{"type": "stop"}` | `{"type": "discarded", "reason": "stopped"}` for a turn in progress, then `{"type": "stopped"}` |

How a turn ends (`ended_by`): after `stop_ms` of silence Smart Turn judges the audio; if it says
the speaker is done (`turn_probability` >= `turn_threshold`) the turn ends (`smart_turn`), unless
the words so far stop on a comma or a word like "and", "because" or "然后", in which case it
waits until `hold_ms` (`smart_turn_held`). Speech resumes the turn; `max_silence_ms` of
silence ends it regardless (`silence`). Settings, all optional in `start`:

| Setting | Default | |
|---|---|---|
| `start_ms` | 160 | speech this long starts a turn |
| `stop_ms` | 300 | a pause this long asks Smart Turn |
| `hold_ms` | 900 | the pause needed when the words sound unfinished |
| `max_silence_ms` | 2000 | ends any turn |
| `preroll_ms` | 320 | audio from before `speech_started` the transcript still gets |
| `vad_threshold`, `turn_threshold` | 0.5, 0.5 | |

From the end of speech to `final` is about `stop_ms` + 65 ms. Read speech (LibriSpeech) still
splits about one sentence in three at long mid-sentence pauses, so a client should treat a new
`speech_started` that comes before its reply has started playing as the same turn: cancel the
reply it began and send both texts together. `speech_started` is also the cue to stop playback
(barge-in); with echo cancellation on, the client may want to wait for the first `partial` too.

### `/v1/stt`: speech to text, one utterance at a time

| Client sends | Server answers |
|---|---|
| `{"type": "start", "language": "auto" \| "en" \| "zh"}` | `{"type": "ready", "language": ...}` |
| binary audio, 16 kHz, any frame size (20 ms is typical) | `{"type": "partial", "text": ...}` each time the transcript grows (the whole text so far) |
| `{"type": "end"}` when the user has finished speaking | `{"type": "final", "text", "language": "en" \| "zh", "audio_ms", "finalize_ms"}` |
| `{"type": "cancel"}` | `{"type": "cancelled"}` |

A new `start` drops an unfinished utterance. The client decides when an utterance ends (voice
activity and turn detection run on the Mac); the server adds 0.6 s of silence at `end` so the
last words get their right context, computed at once rather than waited for. `language` in
`final` is the pinned one, else the model's tag, else whichever script dominates the text.

### `/v1/tts`: text to speech, sentence by sentence

| Client sends | Server answers |
|---|---|
| `{"type": "speak", "id", "text", "language": "auto" \| "en" \| "zh", "voice": "aiden"}` | `{"type": "start", "id", "sample_rate": 24000, "language"}`, binary audio chunks, then `{"type": "end", "id", "audio_ms", "first_audio_ms"}` |
| `{"type": "cancel"}` (the user started talking) | `{"type": "cancelled", "id", "audio_ms"}` for the sentence being spoken, and `{"type": "cancelled", "id"}` for each one queued |

`speak` messages queue and play in order, so a client sends each sentence as soon as the LLM
finishes it. Text is at most 2000 characters. With `language: "auto"` a sentence is Chinese
when its Chinese characters outnumber its Latin words, so "我改了 server.py" stays Chinese.
On `cancel` the server stops making audio at once, but chunks already on their way still
arrive. A client that cancels stops its own playback and drops binary frames until the
`cancelled` for the current sentence, which always comes after that sentence's last chunk.
