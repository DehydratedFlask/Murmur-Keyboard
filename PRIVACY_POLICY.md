# Murmur - Privacy Policy

**Last updated:** December 28, 2026

## Overview

Murmur is a voice-to-text iPhone app with a custom keyboard extension. By
default, Murmur transcribes speech on-device using Moonshine V2 Small.
Other local options include Moonshine V2 Tiny and Medium, Whisper through
WhisperKit, and SenseVoice Small or Parakeet through FluidAudio. An optional cloud dictation mode is available only when
you enable it and configure a supported provider.

## Data Collection

**Murmur does not operate a content server, sell personal data, or use audio or
transcriptions for advertising or tracking.** Specifically:

- **No accounts.** Murmur does not require sign-up, login, or account creation.
- **No analytics or tracking.** Murmur does not use analytics SDKs, advertising SDKs, trackers, or third-party crash reporting services.
- **On-device by default.** Unless you enable cloud dictation, your speech is
  processed locally using your selected model.
- **No Murmur cloud storage.** Murmur has no server or remote database for your
  audio, transcriptions, history, or personal dictionary.
- **Optional providers.** When cloud dictation is enabled, Murmur sends the
  current audio and enabled personal-dictionary spellings directly to the
  provider you selected. That provider processes the request under its own
  terms and privacy policy.

## Microphone Access

Murmur requests microphone permission so you can record speech for
transcription inside the app. Audio is used only while you are actively
dictating. Audio is saved locally as a recoverable recording until its transcript
has been saved successfully or you explicitly discard the recording. Interrupted
and failed recordings remain in the app's Saved recordings section for retry or
discard. Recovery audio is excluded from device backups. It remains on-device
unless you enable cloud dictation or explicitly export a recording.

After a keyboard dictation, Murmur can keep the microphone on for a limited
session so the next dictation starts without opening the app. During that
session, audio between dictations is discarded immediately and is not saved,
transcribed, or sent anywhere. The session ends after the idle time chosen in
**Settings → Session duration** (5 minutes by default), and you can end it at
any time or turn it off by choosing **Immediate**. While you dictate, Murmur
shares a microphone loudness value with its keyboard to animate the waveform.

## Optional Cloud Dictation

Cloud dictation is off by default. Turning it on for the first time requires
acceptance of an in-app disclosure that covers whichever provider you select,
including a provider restored through iCloud. If you previously agreed to
a notice naming one provider, that agreement covers only that provider.
Switching to another provider requires its own existing consent or acceptance
of the new notice.

When enabled and an API key is configured for the selected provider:

- The recorded audio is transmitted over HTTPS to the selected provider.
- Enabled personal-dictionary spellings may be included as recognition hints.
- Murmur stores the API key in the iOS Keychain.
- If the provider is unavailable, Murmur falls back to on-device
  transcription.

If cloud dictation is on and the selected provider has no API key, Murmur
uses on-device transcription and sends no audio.

You can disable cloud dictation at any time in Settings.

## Optional iCloud Sync

iCloud sync is off by default. When you turn it on, Murmur saves your settings,
vocabulary and snippets in your own private iCloud storage so they can be
restored on your other devices. This uses the iCloud account already signed in
on your device. Transcription history, recordings and on-device models are not
synced. If you separately choose to include cloud transcription API keys, those
keys are shared only through iCloud Keychain. Turning sync off stops syncing and
keeps your current settings on your device. If the iCloud account changes,
sync pauses until you confirm sharing your local settings, vocabulary and
snippets with the current account. API key sharing stays off until you turn
it on again.

## Keyboard Extension and Full Access

The keyboard does not log keystrokes or send typed or dictated text off your device. **Full Access** lets it exchange data with the Murmur app through a shared container on your device. Murmur does not use Full Access for advertising, analytics, remote processing, or tracking.

The keyboard uses the current field and nearby text to check where to insert a result. If it cannot confirm the original location, it waits for you to tap **Insert**. A pending result is available for up to 15 minutes after transcription. Inserting it or dismissing it ends that handoff sooner.

For **History**, Murmur keeps a protected local copy of up to five recent saved transcriptions, including voice notes and clipboard captures. It contains each message’s current text, identifier, time and expiration date when applicable. It excludes audio, earlier drafts and the surrounding text from other apps. The keyboard shows previews only when you open History.

History follows your retention setting independently of the 15-minute handoff. Edits and deletions in Murmur update the keyboard list. Use **Settings → Dictation history → Delete all history** to clear saved messages from both.

## Model Download

Murmur downloads the selected speech model during setup or when you choose
a model that is not yet on your device. Moonshine uses MoonshineVoice,
Parakeet and SenseVoice use FluidAudio, and Whisper uses WhisperKit. These
downloads may use Moonshine, Apple or Hugging Face infrastructure over HTTPS. Once the model is ready, on-device
transcription works offline.

## Data Storage

Murmur keeps transcription history (including original recognition output,
polished text, and your saved edits), recoverable recordings, snippets, and your
personal dictionary on-device so you can view past dictations and manage
preferred spellings. History retention applies to all text versions of an entry;
saved recovery recordings remain until transcribed successfully or discarded.
Live preview processes a bounded recent-audio window locally and shares only
session-scoped provisional text with the keyboard. Keyboard style and language
preferences are shared locally through the App Group. Dictate to Clipboard
copies your finished text to the system clipboard when Murmur is active. This
data stays on your device unless you copy or share text yourself, or enable
cloud dictation or iCloud sync as described above. Murmur does not maintain a remote database
of your content.

## Children's Privacy

Murmur does not knowingly collect personal information from anyone, including children under 13.

## Changes to This Policy

If this policy changes, the updated version will be posted here with a new "Last updated" date.

## Contact

If you have questions about this privacy policy, please contact the developer through the support channel listed on the App Store product page.
