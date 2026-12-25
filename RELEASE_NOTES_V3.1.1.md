# Murmur 3.1.1

Murmur 3.1.1 keeps dictation and typing more reliable after 3.1, and the store previews now show the current app.

## Highlights

- **The keyboard stays up.** Choosing Murmur in Messages or another app no longer crashes the keyboard. Letters, delete, space, shift, numbers, symbols, and return type into the host field, including fast typing.
- **Screens clear the tab bar.** Dictate, History, Settings, Language, and Snippets keep their last rows above the tab bar in portrait and landscape.
- **Dictate, History, and Settings are separate.** Onboarding asks for the microphone, the offline model, and optional keyboard setup as clear steps.
- **Recordings you can recover.** An interrupted or failed recording stays in Saved recording. Retry the same audio, keep it, export it, or discard it.
- **History you can edit.** Open a saved message, fix the text, restore the original recognition or the polished version, and save a confirmed spelling to Vocabulary. Verbatim keeps recognition output without filler cleanup, dictionary aliases, or snippets.
- **Pause and live preview.** Pause and resume a recording. Choose Quick message, Thinking time, or Stop manually. Live preview shows recent speech while you talk.
- **Keyboard review and recent messages.** Review finished text before it is inserted. Tap the clock on the keyboard to insert one of the five newest saved messages. If the original field cannot be confirmed, tap Insert within 15 minutes.
- **Shortcuts.** Dictate to Clipboard, Capture a Voice Note, and Finish Dictation are available in Shortcuts. These shortcuts open Murmur.
- **Typing stays in the current field.** Delete, autocorrect undo, double-space, and accents stay tied to the field and caret you are in.
- **App Store previews.** The four preview images in this repo now show current onboarding, Settings, and History screens.
- **Simulator checks.** A simulator checklist, a keyboard crash check, and rapid keyboard tests are in the repo so these failures are easier to catch.

A downloadable unsigned IPA is also published from main.

The attached IPA is an unsigned arm64 device build for downstream signing and verification. It cannot be installed directly until the app and embedded keyboard are signed with an Apple Developer profile that includes Murmur's App Group entitlement.
