<div align="center">

# Murmur 3.1.4

**The voice keyboard that speaks *your* language.**
On-device transcription with Moonshine V2, Whisper, SenseVoice or Parakeet, polished into the text you meant to write — never a verbatim dump of pauses and stutters.

[![iOS](https://img.shields.io/badge/iOS-17+-0af?logo=ios&logoColor=white)](#development)
[![Swift](https://img.shields.io/badge/swift-6-F05138?logo=swift)](https://swift.org)
[![Privacy](https://img.shields.io/badge/transcription-on--device-10b981)](#privacy)
[![Analytics](https://img.shields.io/badge/tracking-none-6366f1)](#privacy)

</div>

---

## Why Murmur

Dictation apps give you a transcript. Murmur gives you a **message**:

- Transcribes speech on-device with [Moonshine V2](https://github.com/moonshine-ai/moonshine-v2), [WhisperKit](https://github.com/argmaxinc/WhisperKit), or [FluidAudio](https://github.com/FluidInference/FluidAudio) for SenseVoice and Parakeet
- **Coding** turns spoken instructions into a prompt with a goal, numbered requirements and a request to verify the implementation
- Restores sentence boundaries, capitalization, commas, periods, question marks, contractions, paragraph breaks
- Removes filled pauses, repeated words, abandoned fragments, self-corrections, and ASR artifacts like `[Pause]` and `[BLANK_AUDIO]` — anywhere in a sentence, not just at the start
- Voice-activity segmentation before transcription: only the stretches that contain speech reach the model, so a fan, a TV or room tone cannot turn into invented words
- Context-aware formatting: the keyboard tells the formatter which kind of field you were in (chat, email, search) and what text surrounds the cursor, so a reply stays a reply and a continuation joins the sentence it continues
- Preserves meaning-bearing words, names, numbers, negation — and your voice
- Personal dictionary with preferred spellings, "sounds like" aliases, per-entry toggles
- Snippets: expand a short trigger ("omw") into longer text while you dictate
- Language selection or auto-detect, session duration, and a configurable history window
- Custom iOS keyboard that dictates in place during a background session and inserts results automatically
- A listening waveform that follows your voice
- System-style typing: character pop-ups, accented variants, and the press
  registered on touch-down rather than on lift
- Autocorrection that waits until you commit the word, puts the original back
  on a single delete, and offers the fix as a tap-to-apply suggestion
- Live Activity in the Dynamic Island: a waveform icon and a running timer while you dictate
- iOS 17+ with Liquid Glass adoption on newer systems

Murmur types the way the system keyboard does — pop-ups, accents, autocorrect
and a suggestion above the keys — plus reliable voice handoff and polished
dictation. No swipe typing and no second keyboard to learn.

## The pipeline: formatter, not rewriter

Murmur runs a guarded two-stage process:

1. **Transcribe** — Moonshine V2 Small handles speech on device by default. The optional
   WhisperKit engine handles 16 kHz audio with VAD, silence
   suppression, and personal-dictionary prompt tokens.
2. **Polish** — on supported devices, Apple Foundation Models acts as a narrow
   formatter: punctuation and disfluency cleanup allowed; rewriting,
   summarizing, translating, or inventing facts forbidden.
3. **Validate** — a faithfulness validator rejects output that adds
   unsupported content, alters protected numbers/negation, leaks model
   metadata, or drifts too far from the raw transcript.
4. **Fall back** — if the local model is unavailable or fails validation,
   Murmur returns a conservative deterministic cleanup instead.

Architecture follows the core principle from
[Amical](https://github.com/amicalhq/amical); Google's Eloquent inspired the
personal dictionary and ready-to-use prose goal (its iOS implementation is not
public — Murmur bundles nothing of it).

## Keyboard flow

iOS doesn't let third-party keyboards record audio directly, so Murmur uses a
handoff:

1. Choose a model and tap **Install and Continue**. Setup can continue while the model downloads.
2. Add Murmur in iOS Settings and turn on **Allow Full Access**. Return to setup and type a letter with Murmur in the test field to verify both keyboard input and Full Access.
3. Tap **Start** on the Murmur keyboard.
4. Once the swipe guide appears, swipe right along the bottom bar to return
   to your app. Murmur keeps listening in the background.
5. Tap the keyboard checkmark to finish. Murmur inserts the result automatically
   at the original cursor, even if iOS reloaded the keyboard and the field still
   matches. If the location changed or cannot be verified, tap **Insert** within
   15 minutes. Review mode always waits for confirmation.
6. For the next 5 minutes, **Dictate** on the keyboard starts recording right
   where you are. Each dictation restarts that window. Change it in
   **Settings → Session duration**, or end the session from the keyboard’s
   sliders menu or the Dictate screen. The microphone stays on during a session,
   and audio is saved only while you dictate. Low Power Mode or a warm iPhone
   limits a session to 5 minutes, and after 20 idle minutes Murmur frees the
   speech model and reloads it on the next dictation.

### Reuse a recent transcription

Open the updated Murmur app once to load your existing history. On the keyboard,
tap the clock beside the sliders to see the five newest saved messages, including
voice notes and clipboard captures. Tap a preview to insert the full saved text,
or tap **Back** to return to typing. This feature requires Full Access.

To start another recording without inserting a pending result, open the sliders
menu and tap **Dismiss pending dictation**. The message stays in History.

The 15-minute limit applies to the pending **Insert** action. History follows
**Settings → Dictation history**. Editing a message updates its text without
moving it to the top. Deleting a message also removes it from keyboard History.

## Personal dictionary

**Settings → Vocabulary**: add names, jargon, preferred
capitalization (`Siobhan` ← "shiv on"). Stored locally; entries bias
WhisperKit, optional cloud providers, and the local cleanup model.
Murmur also corrects common misrecognitions of popular AI, tech and internet
terms, and your own entry for the same word takes precedence.

## iCloud sync

Turn on **Settings → Sync settings with iCloud** to save and restore your
settings, vocabulary and snippets through the iCloud account on your iPhone.
Sync then runs in the background. On-device models and history stay on the
device. **Include cloud API keys** is a separate option that shares API keys
through iCloud Keychain. Both options are off by default.

Murmur merges snippets and vocabulary entry by entry. When the same entry
changes on both devices, the pending local edit wins on the device syncing it.
Changing iCloud accounts turns sync off. Turn it back on and confirm before
sharing local content with the current account. Key sharing stays off until
you enable it separately.

## Capture, review, and recovery

- Interrupted/failed recordings stay in **Saved recording** cards. Retry the same audio, keep it for later, export it, or discard it. Successful transcription removes recovery audio after history is saved.
- Tap history to edit text, restore original recognition output or polished text, and save a confirmed spelling correction to Vocabulary. Older history remains readable; originals are available only for new dictations.
- Moonshine V2 Tiny, Small (default) and Medium support English. SenseVoice Small supports English, Mandarin, Cantonese, Japanese and Korean. Whisper Tiny, Base and Small support 99 languages. Parakeet supports 25. Changing models filters the language menus. Murmur preserves existing model choices. Change the engine, check download status, or delete unused downloaded models in **Settings → On-device models**. Optional cloud transcription has its own page under **Settings → Cloud dictation**.
- Pause/resume a recording and choose **Quick message**, **Thinking time**, or **Stop manually** in Settings. Live preview shows provisional recent speech using the existing local model.
- Open the keyboard’s sliders menu to change **Formatting style** or **Dictation language**. Enable **Review before inserting** to review or edit finished text before inserting it.
- Add **Dictate to Clipboard**, **Capture a Voice Note**, or **Finish Dictation** in Shortcuts. Assign a capture shortcut to the Action Button; running it again during recording finishes the session. On iOS 18 and later with Live Activities on, recording starts without leaving the current app. **Dictate to Clipboard** inserts the text when the Murmur keyboard is open; otherwise Murmur opens to copy it.
- Verbatim preserves recognition output without filler cleanup, dictionary alias replacement, or snippet expansion.

## Privacy

On-device dictation and cleanup stay local. No analytics, tracking, account
requirement, or content server. Optional cloud dictation is off by default;
when enabled, audio and active dictionary spellings go only to the provider
you choose. See the [Privacy Policy](PRIVACY_POLICY.md).

## Development

Murmur targets iOS 17 and later. Open `Murmur.xcodeproj` in Xcode 27
with Swift 6 and choose the **Murmur** scheme, or build for the simulator
from the repository root.

```sh
xcodebuild -project Murmur.xcodeproj \
  -scheme Murmur \
  -destination 'generic/platform=iOS Simulator' \
  build
```

iCloud sync needs the iCloud capability enabled for `com.murmurkeyboard.app`.
The app uses iCloud key-value storage, so no iCloud container or schema is needed.

## Support

If Murmur is useful to you, [buy me a coffee](https://www.buymeacoffee.com/tgn5dq5j8xs).

## License

MIT

---

<div align="center">
<sub>Speak freely. Sound sharp.</sub>
</div>
