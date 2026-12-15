# Peek

An AI that lives next to your cursor on macOS. Press a key, ask about what's on your screen, by typing or by voice, and get an answer in under a second. When it helps, Peek's own cursor flies to the button or menu it's talking about.

Native SwiftUI, a 440 KB app, no Electron, no account, no server. Bring your own key.

Works with **Claude Code (your Claude Pro or Max plan, no API key)**, **Groq, OpenRouter, Gemini, Ollama, OpenAI, Anthropic, DeepSeek, Kimi, MiniMax** and any OpenAI-compatible endpoint (LM Studio, vLLM, llama.cpp).

## Use it

| Do this | To |
| --- | --- |
| Tap **⌥ Space** | open the panel and type a question |
| Hold **⌥ Space**, speak, release | ask by voice |
| **Esc** | stop the reply, press again to close |

The shortcut can be changed in Settings.

## Why it's fast

Most of the wait in a screen assistant is setup work done after you ask. Peek does it before.

- **Work starts on key-down.** The moment the shortcut is pressed, Peek takes the screenshot and opens the TLS connection to your provider, while you're still typing or talking.
- **Warm connections.** One shared `URLSession` keeps HTTP/2 connections alive between questions. No new handshake per question.
- **Warm capture.** The first ScreenCaptureKit capture in a process costs ~400 ms. Peek takes a throwaway shot at launch, so each real one takes ~55 ms.
- **Small images.** Screenshots are downscaled to 1280 px and sent as JPEG (~100 KB), so uploads and prefill are quick. Text stays readable.
- **On-device speech.** Voice is transcribed on your Mac as you speak. On release, Peek waits at most 250 ms for the final text.
- **Streaming all the way.** Tokens render as they arrive, and the voice starts after the first sentence, not the last.
- **No thinking tax.** Reasoning is turned off for Ollama and Gemini, where it can add seconds before the first word.
- **No open animation.** You'll open it many times a day, so it appears instantly.

The panel shows the time to the first token on every answer, so you can compare providers yourself. From the terminal:

```sh
build/Peek.app/Contents/MacOS/Peek --ask --provider groq "what is on my screen?"
build/Peek.app/Contents/MacOS/Peek --ask --bench-capture
```

## Build

Needs macOS 14+ and the Xcode Command Line Tools (full Xcode is not required).

```sh
git clone <this repo> && cd peek
./build.sh --run
```

On first run Peek opens Settings: choose a provider, paste a key (stored in your Keychain), and allow Screen Recording, Microphone and Speech Recognition.

For free and private use, install [Ollama](https://ollama.com), run `ollama pull gemma3:4b`, and choose Ollama.

> Ad-hoc signed builds get a new signature each time, so macOS may ask for permissions again after a rebuild. Sign with your own identity to avoid that: `SIGN_ID="Developer ID Application: Your Name" ./build.sh`

## Claude Pro or Max, no API key

If [Claude Code](https://claude.com/claude-code) is installed and signed in, Peek uses it by default and answers are billed to your Claude plan. Peek runs the `claude` CLI as a bare session: no tools, MCP servers, hooks or settings, and a short system prompt of its own. The screenshot goes in as an image, not through a file-reading tool call.

Starting the CLI takes about a second, so Peek always keeps one process started and waiting, and starts the next one as soon as a question uses it. Measured with a screenshot: first token in ~0.65 s on `haiku`, ~0.8 to 1.1 s on `sonnet`. The waiting process uses about 180 MB.

## Pointing

When a screenshot is sent, the model is told it can start its reply with `[POINT:x,y:label]` in screenshot pixels. Peek strips the tag from the text (half-written tags never flash on screen), maps the pixels to screen points on the right display, and springs its own cursor there. Pointing quality depends on the model's vision; larger cloud models are far more accurate than small local ones.

## Layout

| File | What it does |
| --- | --- |
| `Assistant.swift` | hotkey flow, tap vs hold, request lifecycle |
| `ClaudeCode.swift` | the Claude Code provider: pre-started CLI processes, stream-json in and out |
| `LLMClient.swift` | streaming for OpenAI-compatible and Anthropic APIs, connection warming |
| `ScreenGrabber.swift` | ScreenCaptureKit capture, downscale, JPEG |
| `Voice.swift` | push-to-talk speech recognition, sentence-by-sentence speech |
| `ReplyParser.swift` | system prompt, point-tag parsing |
| `AssistantPanel.swift`, `AssistantView.swift` | the floating panel |
| `PointerOverlay.swift` | the flying cursor |
| `Providers.swift`, `Settings.swift`, `Keychain.swift` | providers, preferences, keys |

## License

MIT
