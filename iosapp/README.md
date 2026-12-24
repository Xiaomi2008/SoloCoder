# SoloCoder for iPhone

Two tabs:

**My Mac** drives SoloCoder on your Mac: ask for work in a folder you have shared, watch it,
approve or refuse each edit and command, stop it, and reopen the Mac's chats. The work goes on
when the phone locks or loses its connection, and the phone catches up when it returns. Both
need [Tailscale](https://tailscale.com), signed in to the same account. On the Mac, turn on
Settings → iPhone remote control, add a folder, and choose *Pair an iPhone*; here, scan the
code. How it is kept safe: `dev_docs/agent-service-protocol.md`, section 9.

**Chat** talks to the models on your own server (Basalt, or anything with an OpenAI-compatible
API) from anywhere, through a tunnel such as Pinggy. It runs no tools and touches no files.

* Streaming answers with their thinking, code blocks, pictures for models that take them,
  model and thinking level from the title.
* Chats are kept on the phone; the API key is in its Keychain.
* A model that is not loaded is loaded by the first message; the app says so and waits.
* Leaving the app gives a running answer some seconds to finish, then it is stopped
  and can be asked again.

## Building

Needs Xcode and `xcodegen` (`brew install xcodegen`):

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

The My Mac tab is tested against a stand-in for the Mac. `python -m tests.phone_server` prints
a pairing link for `TEST_RUNNER_PAIRING_LINK`; with `real` after it, it uses your models, and the
link goes in `TEST_RUNNER_REAL_PAIRING_LINK` for the test that taps through the screens.
