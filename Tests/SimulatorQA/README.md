# Simulator QA checklist

Manual and scripted checks for the Murmur app and keyboard extension on an iOS
Simulator. Unit tests under `Tests/MurmurTextProcessingTests` and
`Tests/MurmurRuntimeTests` cover text policy, model scheduling, and rapid-press
commit guards. They do not replace this checklist.

## Prerequisites

- macOS with Xcode and an iOS Simulator runtime
- `xcrun simctl list devices` succeeds
- Murmur built and installed, including `MurmurKeyboard.appex`
- Software keyboard visible: Device Hub → Device → Keyboard → Toggle Software
  Keyboard, with Simulate Hardware Keyboard off

Preflight:

```sh
Tests/SimulatorQA/check-simulator.sh
```

After selecting Murmur in a host app, fail the run if the extension crashed:

```sh
Tests/SimulatorQA/check-keyboard-crash.sh
```

## 1. On-device model load

1. Delete the app, reinstall, and launch it for a cold start.
2. Finish or skip onboarding far enough for model preparation to start.
3. Record the status text until it reads ready. Note download percent, load
   state, errors, and any blank or stuck screen.
4. Terminate and relaunch. Record how long until **Ready for on-device
   recognition**.
5. In Settings, expand **Model details**, tap **Reload Model** and confirm the model returns to ready.

Pass: cold start and relaunch both reach ready, with no blank or stuck screen.

## 2. Keyboard typing

With Murmur selected in a text field, type letters, delete, space, return, and
shift. Switch letter, number, and symbol modes.

With the keyboard visible, switch iOS between Light and Dark. Repeat after
switching apps and returning from dictation. Check letter keys, numbers,
modifiers, pressed keys, long-press accents, and the space bar.

Pass: keys type correctly and change layouts. A dark tray has charcoal keycaps
and light labels. A light tray has light keycaps and dark labels.

## 3. Fast typing

Rapidly tap a known string such as `hello world`.

Pass: the field matches the keys pressed, with no dropped or duplicated
characters and no freeze.

## 4. Other user-facing functions

Exercise onboarding, microphone permission, Dictate / History / Settings,
vocabulary, snippets, language, recording controls, history, theme, keyboard
setup, and keyboard switching.

Check that Settings starts with Models (Whisper Tiny on first launch), then
Formatting, with Recording last. Choose another model and relaunch.

Pass: each control opens and keeps the choice the user made. Recording needs a
microphone; the simulator may not provide one.

## 5. Layout

Check Dictate, History, and Settings in portrait and landscape on at least one
current iPhone simulator. Look for clipping, overflow, tab-bar overlap, and
safe-area problems.

Pass: text and controls stay inside the safe area and remain tappable.

## 6. Real iOS keyboard

1. Settings → General → Keyboard → Keyboards → Add New Keyboard → Murmur.
2. Open Murmur and turn on Allow Full Access.
3. Focus a text field in Messages or Safari, long-press the globe key, and
   choose Murmur.
4. Confirm the Murmur keyboard UI appears and types into the host app.

Pass: Murmur stays selected and the host field receives the typed text.

## Recorded run: 24 Dec 2026, iPhone 27.2, iOS 27.2

| Check | Result | Observation |
| --- | --- | --- |
| Cold model load | Pass | Whisper Tiny download then load. Ready at 56.8s. Cached size 79.4 MB. No blank or stuck screen. |
| Relaunch model load | Pass | Ready at 3.0s. |
| Reload Model | Pass | Ready again at 2.9s. |
| Keyboard typing | Fail | Murmur never drew its keys, so letters, delete, space, return, shift, and modes could not be typed. |
| Fast typing | Fail | Blocked by the same keyboard crash. |
| App settings and setup | Pass with gaps | Onboarding, microphone prompt, dictionary, snippets, language, theme, recording toggles, and history opened. Start recording aborted in the simulator audio stack; saved recordings remained. |
| Layout | Fail | Portrait tab bar covers lower Settings and Dictate links. Landscape tab bar covers Dictate, History, and Snippets content. Language rows sit under the tab bar. |
| Real iOS keyboard | Fail | Murmur can be added and Full Access enabled. Choosing Murmur crashes the extension in `KeyboardViewController.viewDidLoad` at `textDocumentProxy.documentIdentifier`. iOS falls back to the system keyboard. |

Crash signature: `EXC_BREAKPOINT` / `SIGTRAP` in
`UUID._unconditionallyBridgeFromObjectiveC`, called from
`KeyboardViewController.swift:34`.

Rechecked at 8:49 PM ET on the same simulator: relaunch still showed Whisper
Tiny ready within 3 seconds, and choosing Murmur in Messages search crashed the
extension again. `check-keyboard-crash.sh` failed on
`MurmurKeyboard-2026-12-24-174907.ips`.
