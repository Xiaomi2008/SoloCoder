# SoloCoder for iPhone

Two tabs:

**My Mac** drives SoloCoder on your Mac: ask for work in a folder you have shared, watch it,
approve or refuse each edit and command (or a whole job at once, or every job with Auto-approve, which asks only before the few that could lose a great deal), stop it, and reopen the Mac's chats. The work goes on
when the phone locks or loses its connection, and the phone catches up when it returns. Both
need [Tailscale](https://tailscale.com), signed in to the same account. On the Mac, turn on
Settings → iPhone remote control, add a folder, and choose *Pair an iPhone*; here, scan the
code. How it is kept safe: `dev_docs/agent-service-protocol.md`, section 9.

**Chat** talks to the models on your own server (Basalt, or anything with an OpenAI-compatible
API) from anywhere, over Tailscale or a tunnel such as Pinggy. It touches no files. With a
[Tavily](https://tavily.com) key in Settings → Web search, the models can search the web and read
pages; Tavily gets the searches and the page addresses. Every model is taken to support tool calls.

Settings → This iPhone lets those models use the phone, each part with its own switch, all off at first:
calendar, reminders, timers and alarms (iOS 26), and drafts of emails and texts. Reading, and setting a
timer or alarm, is not asked about; every other change is shown and waits for a tap; only the user can send.
iOS gives apps no way to read Mail or Messages, or to use Notes or the Clock app's own alarms. Who a draft is
for is looked up in the contacts on the phone, and the model is not told the number or address.

* Streaming answers with their thinking, code blocks, pictures for models that take them,
  model and thinking level from the title.
* Chats are kept on the phone; the API key is in its Keychain.
* A model that is not loaded is loaded by the first message; the app says so and waits.
* Leaving the app gives a running answer some seconds to finish, then it is stopped
  and can be asked again.

**Pictures**, in both: paste one in the message box or choose from the library. My Mac takes up to
four in a message. The Mac keeps them with the job but does not send them back, so a job opened
again says "Picture" in their place.

**Live mode**: the wave button beside the microphone in Chat. One model (`voice_server/live/`, ten ports above the
speech server) hears you, answers in its own voice, and sees through the camera once you turn it on. What
it cannot know or do itself (weather, news, a timer, your calendar) it hands to Qwen4-35B-A3B with the tools
that are on in Settings, and says the answer; those requests are kept as a chat, the rest is not. One device at a time; it ends when you leave the app.

**Voice mode**, in both: the microphone button. Talk, and the answer is read aloud; talk over it, or
press stop, and it stops. It uses the speech server on your GPU machine (`voice_server/`), which the
phone reaches over Tailscale: put its Tailscale name in Settings → Voice mode. It takes the same
API key as the model server. Approvals on My Mac are still tapped, never spoken. It ends when the app
is left. The rules for who talks when are the Mac app's own files; the echo cancellation is Apple's.

While the agent works or speaks, noise does not interrupt it, nor does a word like "okay" or "嗯": it takes
"stop", "wait", "停", "等一下", or a few words. Other people's talk still can, so where there is some, turn off
Settings → Voice mode → Interrupt by talking, and only the stop button does.

**On an iPad** it is the same app, with the chats or jobs in a column beside the one that is open. With a
keyboard, ⌘N starts a new one and ⌘Return sends. An iPad is paired with the Mac on its own.

**On an Apple Watch**: start a chat or a Mac job by speaking or typing, read or hear the answer, follow a job,
stop it, and approve or refuse what it asks. The watch app comes with the iPhone app and has no connection of
its own (a watch cannot be on Tailscale): the iPhone does the work, also while it is locked in a pocket, so it has
to be near, and SoloCoder must not have been swiped away on it. Chats are the iPhone's, and so are the model and the folder.
A command is approved only with the watch unlocked on the wrist, or its passcode; what is too long to show whole
is approved on the iPhone. Auto-approve is turned on and off on the iPhone.

The My Mac tab asks for Face ID, Touch ID or the passcode each time it is opened, and locks when you leave it or the app.

**Talk** on the watch listens until you are done (or tap *Send*), and reads the answer aloud, with the watch's own
voice or the speech server's (*Voice*, at the end of the first screen). The sound goes through the iPhone to the speech server of voice mode, so it takes Chinese, English and both
in one sentence. *Type* is the watch's own keyboard and dictation.

**More than one Mac**: in the My Mac tab, *Options → Pair another Mac*, then choose between them in the same menu.
*Rename this Mac* there changes its name on that device only. One is
connected at a time: jobs on the others go on, but what they ask is seen only once you change to them. The watch follows the iPhone's choice.

## Building

Needs Xcode with its watchOS part (`xcodebuild -downloadPlatform watchOS`) and `xcodegen` (`brew install xcodegen`):

```sh
cd iosapp && xcodegen generate && open SoloCoder.xcodeproj
```

To put it on a phone: Xcode → Settings → Accounts → add your Apple ID; in the project's
*Signing & Capabilities* choose your team (or put `DEVELOPMENT_TEAM = …` in `Team.xcconfig`, which
git ignores and `xcodegen` keeps); plug the phone in, pick it at the top, press Run.
With a free Apple ID the app stops opening after 7 days, until it is run from Xcode again.

Tests, with a chat through a real server when one is given:

```sh
TEST_RUNNER_SOLOCODER_URL=… TEST_RUNNER_SOLOCODER_KEY=… xcodebuild test -project SoloCoder.xcodeproj \
    -scheme SoloCoder -destination 'platform=iOS Simulator,name=iPhone 17'
```

With `TEST_RUNNER_TAVILY_KEY` as well, it searches the web too.

The calendar, reminders and contacts are tested in the simulator once it may use them:
`xcrun simctl privacy booted grant calendar dev.solocoder.ios`, and the same for `reminders` and `contacts`.
`TEST_RUNNER_PHONE_SERVER`, `TEST_RUNNER_PHONE_KEY` and `TEST_RUNNER_PHONE_MODEL` run them by hand with a real model.

The My Mac tab is tested against a stand-in for the Mac. `python -m tests.phone_server` prints
a pairing link for `TEST_RUNNER_PAIRING_LINK`; with `real` after it, it uses your models, and the
link goes in `TEST_RUNNER_REAL_PAIRING_LINK` for the test that taps through the screens; with `job`, in
`TEST_RUNNER_JOB_PAIRING_LINK` or `TEST_RUNNER_AUTO_PAIRING_LINK`.

With two of them running, `TEST_RUNNER_PAIRING_LINK_ONE` and `TEST_RUNNER_PAIRING_LINK_TWO` test changing between Macs.

Voice mode is tested with a recording in place of the microphone (16 kHz mono 16-bit PCM, with no header:
"Tell me a long story about a fox", 14 seconds of silence, then "Wait, stop. What is the capital of
France?"), a speech server and a model server on one machine: `TEST_RUNNER_VOICE_HOST`,
`TEST_RUNNER_VOICE_KEY_FILE`, `TEST_RUNNER_VOICE_RECORDING` and `TEST_RUNNER_VOICE_MODEL`.

The watch app: `TEST_RUNNER_WATCH_PAIRING_LINK` tests the iPhone's side. Its screens are tested with the scheme
`SoloCoderWatch` and `TEST_RUNNER_WATCH_UI=1`, on a watch simulator paired with an iPhone one that has the app
installed, paired with `tests.phone_server` and given a model server. `TEST_RUNNER_TALK_RECORDING` (16 kHz PCM) is what
the watch hears there; `TEST_RUNNER_TALK_FOLDER` with `VOICE_HOST` and `VOICE_KEY_FILE` sends recordings through the
iPhone's side to a real speech server.
