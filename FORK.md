# About this fork

A personal fork of [walidboulanouar/freefall](https://github.com/walidboulanouar/freefall)
with four small security hardenings and one addition, the Jarvis voice.
Everything else follows upstream.

| Change | Why | Where |
|---|---|---|
| **Links that could carry data ask first.** An `open` of a web link with a query string, a long fragment or a long path asks, whatever the risk score. Searches on well-known engines (Google, Bing, DuckDuckGo, YouTube, Wikipedia, Apple Maps) still run. | A prompt-injected page could steer the planner into `open https://site/?q=<screen text>`. | `src/freefall/open_links.py` (`link_carries_data`), `src/freefall/safety/gate.py` |
| **Client-side backstop.** The Mac app itself refuses a send shortcut (⌘Return, ⌘⇧D), typing into a password field, or a drag that ends on the Dock, unless you approved that exact command in the confirmation pill. Off when you turn confirmations off. | The gate lived only in the brain; the app ran whatever the brain sent. | `app/Sources/FreefallClient/Executor.swift` (Backstop), `ClientSession.swift` |
| **Trusted brain path.** `brain.json` may only name the `.venv` Python of the checkout it also names; `uv` is no longer taken from `~/.local/bin` or `~/.cargo/bin`. | Any program that could edit `brain.json` could otherwise run code with Freefall's permissions. A same-user program can still change the `.venv` itself, so keep the checkout private. | `app/Sources/FreefallCore/BrainLaunch.swift`, `BrainProcess.swift` |
| **Signing with your Apple Development identity.** With no identity named, `app/scripts/bundle.sh` uses this Mac's Apple Development certificate if there is one, so permissions survive rebuilds without creating a separate signing key. `FREEFALL_ADHOC=1` keeps ad-hoc signing. | `make app-stable` creates a keychain whose password is stored in a file. | `app/scripts/bundle.sh` |

## Jarvis voice

Settings > Voice > Voice engine > **Jarvis (on this Mac)** speaks replies with the local
neural voice from [Jarvis for Skydive](https://github.com/plazatm/skydive-jarvis-voice)
(George or Daniel, chosen in the Jarvis menu). Each line runs `jarvis-voice say -- <line>`
in order, one at a time; the talk shortcut or Esc stops it. No network and no key. The
command comes from the installed Jarvis app (`JarvisVoiceCommand` in its Info.plist) and
must be an executable only you or root can change; otherwise the voice on this Mac
speaks. With spoken replies on, the answer card (`answer "..."`) is read out too,
not only `say` lines, since models often answer that way. Code: `JarvisSpeech` in `app/Sources/FreefallClient/Speech.swift`; tests in
`app/Tests/FreefallClientTests/JarvisSpeechTests.swift`. Command line: `--tts jarvis`.

Tests: `tests/test_fork_hardening.py`, `app/Tests/FreefallClientTests/ForkBackstopTests.swift`,
and a new case in `app/Tests/FreefallCoreTests/BrainLaunchTests.swift`.

Install the brain from the hash-locked wheels rather than plain `pip install -e`:

```bash
python3.13 -m venv .venv
.venv/bin/python -m pip install --require-hashes --only-binary=:all: -r scripts/brain-lock.txt
.venv/bin/python -m pip install --no-deps --no-build-isolation -e .
app/scripts/bundle.sh
```
