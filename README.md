<p align="center">
  <img src="assets/readme/petal-icon.png" alt="Petal app icon" width="120" height="120">
  <h1 align="center">Petal for macOS</h1>
</p>

<p align="center">
  Petal is a native macOS app for fast, local-first audio transcription in a clean, minimal interface.
</p>

<p align="center">
  <a href="https://petal.optimalapps.ca">Website</a> · <a href="https://petal.optimalapps.ca/blog">Dictation guides</a>
</p>

<p align="center">
  <a aria-label="Download Latest Version" href="https://github.com/Aayush9029/petal/releases/latest">
    <img alt="Download Latest Version" src="https://img.shields.io/badge/Download%20Mac%20Version-black.svg?style=for-the-badge&logo=apple">
  </a>
  <a aria-label="Download for Windows" href="https://github.com/Aayush9029/petal-windows">
    <img alt="Download for Windows" src="assets/readme/download-windows.svg">
  </a>
  <a aria-label="Download iOS Version" href="https://apps.apple.com/ml/app/petal-ai-voice-recorder/id6759932376">
    <img alt="Download Latest Version" src="https://img.shields.io/badge/Download%20iOS%20Version-white.svg?style=for-the-badge&logo=appstore">
  </a>
</p>





  <p align="center">
    <img src="https://github.com/user-attachments/assets/3b5190e8-fe02-4225-9b77-f57c2127fe8d" width="100%">
            <video src="https://github.com/user-attachments/assets/bd173a8c-604d-4e56-8d39-fb6c63481113"/></video>
  </p>

## Telegram TinyASR

On Apple silicon, open **Settings > Models** to download [Telegram TinyASR](docs/tinyasr.md) for offline dictation and file transcription. Choose English, Russian and Ukrainian, or the smaller Latin pack for English, Spanish, Italian and Portuguese. The Metal 4 packs each take about 32 MB.

## Petal W1

[Petal W1](https://huggingface.co/Aayush9029/petal-w1) is Petal's optional on-device cleanup model for polishing dictation locally.

## Cloud Models

You can also clean up dictation with your own OpenAI, Anthropic, OpenRouter, or OpenAI-compatible server (such as Ollama or LM Studio) in **Settings > Intelligence**, with optional per-app routes in **Settings > Router**. Keys stay in your macOS Keychain.

## Command Line

Transcribe audio files from the terminal with any model downloaded in Petal:

```sh
alias petal=/Applications/Petal.app/Contents/MacOS/petal

petal models
petal transcribe meeting.m4a
petal transcribe memo.wav -m telegram-tinyasr
petal transcribe memo.wav -m cohere-transcribe -o memo.txt
```

Run `petal --help` for all options.

  
<a aria-label="Download iOS Version" href="https://apps.apple.com/ml/app/petal-ai-voice-recorder/id6759932376">
    <img width="100%" alt="petal-ios-app" src="https://github.com/user-attachments/assets/2c45a446-99a0-4ce0-9236-81c4667014a6" />
</a>





