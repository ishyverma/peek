# Peek

An AI that sees your screen and does the work for you on macOS. Hold **fn**, say what you want ("open YouTube in Brave and play the Avengers Doomsday trailer"), let go. Peek's own cursor moves across your screen, clicking and typing, with a numbered bubble saying what it sees and does. Ask a question instead ("where do I turn on dark mode?") and the bubble appears right at the spot.

Peek never talks. Everything it does is shown on screen.

Native SwiftUI, a 560 KB app, no Electron, no account, no server. Runs on your Claude Pro or Max plan through Claude Code, or bring a key for **Groq, OpenRouter, Gemini, Ollama, OpenAI, Anthropic, DeepSeek, Kimi, MiniMax** or any OpenAI-compatible endpoint.

## Use it

| Do this | To |
| --- | --- |
| Hold **fn**, speak, release | give a task or ask a question by voice |
| Tap **⌃⌥ Space** | open the command bar and type |
| Click the mic in the bar | talk; click again to send |
| **Esc** or the stop button | stop Peek at once and take back control |

What you say appears in the bar as you say it. If fn opens the emoji picker, set System Settings › Keyboard › "Press fn key to" to Do Nothing.

## Voice in any language

Peek listens all the time and lives beside your cursor as a small blue blob. What you say shows in a pill under it; when Peek works, the blob leaves your cursor and flies to each thing it clicks, with a stop button in the pill.

- **Hindi, Hinglish and more.** In India Peek picks Apple's mixed Indian model, which understands "YouTube kholo aur lofi chalao" as easily as English. Settings › Speech › Language has Hindi, Tamil, Bengali, Spanish, Japanese and others. All of it runs on your Mac.
- **Names it can't hear, it fixes.** "perch dot versal dot app" becomes perch.vercel.app. Peek turns spoken forms into written ones, then matches web addresses by sound against the names you add in Settings and the sites you visit most (read from Brave, Chrome, Arc or Edge, plus every vercel.app, netlify.app or github.io site you've opened). The model gets the same list to fix what's left.
- **Talking to a friend isn't a command.** Each sentence goes to the model with the last minute of nearby speech, and anything said to a person ("tu kal aa raha hai?") is ignored. A command in the middle of a chat still works, and "hey Peek, ..." always does. While a video or music plays, only "hey Peek" counts.
- Say "stop", "ruko" or "bas" to stop.
- **It looks things up.** When Peek doesn't know the steps ("remove the background in Figma") or needs current facts, it searches the web on its own (DuckDuckGo, no key), reads the top pages, then does the task. Your browser stays as it is.
- **Always on.** Peek opens when you log in (Settings › Behavior › Open Peek when I log in) and starts listening straight away.

### Things to try

| Say | Peek |
| --- | --- |
| "Brave mein YouTube kholo aur lofi chalao" | opens YouTube in Brave and plays a lofi video |
| "Calculator kholo aur 2 plus 2 karo" | opens Calculator and types 2+2= |
| "Excalidraw mein Voice, Peek aur Done ka flowchart banao" | draws three boxes joined by arrows |
| "Settings mein dark mode kahan hai?" | points at the setting without clicking |
| "search the web: latest Swift version" | looks it up and answers |

## Doing tasks

Peek works in steps. Each step it looks at a fresh screenshot, writes one sentence about what it sees and will do, then runs up to four actions: click, double or right click, type, press keys, scroll, open an app, or open a link (optionally in a named browser). It repeats until the task is done.

- Peek's cursor flies to each target before clicking, so you can follow along.
- Your own Escape stops it instantly. Peek tags the keys it presses itself, so its own Escape never stops it.
- It will not pay, buy, delete or message other people unless you asked for exactly that.
- Settings › "Let Peek use your computer": Always allowed (default), Ask me first, or Never.

Example, measured on Claude Sonnet: "open youtube in brave and open the avengers doomsday trailer" had the trailer open in 10 s and was confirmed done in 20 s.

## Why it's fast

Most of the wait in a screen assistant is setup work done after you ask. Peek does it before.

- **Work starts on key-down.** The moment the shortcut is pressed, Peek takes the screenshot and opens the TLS connection to your provider, while you're still typing or talking.
- **Warm connections.** One shared `URLSession` keeps HTTP/2 connections alive between questions. No new handshake per question.
- **Warm capture.** The first ScreenCaptureKit capture in a process costs ~400 ms. Peek takes a throwaway shot at launch, so each real one takes ~55 ms.
- **Small images.** Screenshots are downscaled to 1280 px and sent as JPEG (~100 KB), so uploads and prefill are quick. Text stays readable.
- **On-device speech.** Voice is transcribed on your Mac as you speak. On release, Peek waits at most 250 ms for the final text.
- **Streaming all the way.** Text renders as it arrives, in the bar or in the bubble on screen.
- **No thinking tax.** Reasoning is turned off for Ollama and Gemini, where it can add seconds before the first word.
- **No open animation.** You'll open it many times a day, so it appears instantly.

The panel shows the time to the first token on every answer, so you can compare providers yourself. From the terminal:

```sh
build/Peek.app/Contents/MacOS/Peek --ask --provider groq "what is on my screen?"
build/Peek.app/Contents/MacOS/Peek --ask --bench-capture
build/Peek.app/Contents/MacOS/Peek --do "open youtube in brave and play a lofi mix"
```

## Build

Needs macOS 26+ (for Apple's new on-device speech model) and the Xcode Command Line Tools (full Xcode is not required).

```sh
git clone <this repo> && cd peek
./build.sh --run
```

On first run Peek opens Settings: choose a provider, paste a key (stored in your Keychain), and allow Accessibility (for fn and actions), Screen Recording, Microphone and Speech Recognition.

For free and private use, install [Ollama](https://ollama.com), run `ollama pull gemma3:4b`, and choose Ollama.

> Ad-hoc signed builds get a new signature each time, so macOS may ask for permissions again after a rebuild. Sign with your own identity to avoid that: `SIGN_ID="Developer ID Application: Your Name" ./build.sh`

## Claude Pro or Max, no API key

If [Claude Code](https://claude.com/claude-code) is installed and signed in, Peek uses it by default and answers are billed to your Claude plan. Peek runs the `claude` CLI as a bare session: no tools, MCP servers, hooks or settings, and a short system prompt of its own. The screenshot goes in as an image, not through a file-reading tool call.

Starting the CLI takes about a second, so Peek always keeps one process started and waiting, and starts the next one as soon as a question uses it. Measured with a screenshot: first token in ~0.65 s on `haiku`, ~0.8 to 1.1 s on `sonnet`. The waiting process uses about 180 MB.

## Pointing

The model writes tags like `[POINT:x,y:label]`, `[CLICK:x,y:label]`, `[TYPE:text]` or `[URL:link|Brave Browser]` in screenshot pixels. Peek strips them from the text as it streams (half-written tags never flash on screen), maps pixels to screen points on the right display, and moves its cursor there. Accuracy depends on the model's vision: Sonnet is the default for Claude Code because its clicks land reliably.

## Layout

| File | What it does |
| --- | --- |
| `Assistant.swift` | fn and shortcut flow, the answer and task loop, stopping |
| `Agent.swift` | performs clicks, typing, keys, scrolling, opening apps and links |
| `FnKey.swift` | hold-fn-to-talk without breaking fn shortcuts |
| `ClaudeCode.swift` | the Claude Code provider: pre-started CLI processes, stream-json in and out |
| `LLMClient.swift` | streaming for OpenAI-compatible and Anthropic APIs, connection warming |
| `ScreenGrabber.swift` | ScreenCaptureKit capture, downscale, JPEG |
| `Voice.swift` | on-device speech recognition |
| `ReplyParser.swift` | system prompt, parsing point and action tags |
| `AssistantPanel.swift`, `AssistantView.swift` | the command bar |
| `PointerOverlay.swift` | Peek's cursor and step bubble |
| `Providers.swift`, `Settings.swift`, `Keychain.swift` | providers, preferences, keys |

## Known limitations

- Peek can still report a task as done when it isn't, most often in drawing apps where opening the page is the easy part. Check the screen, and say what's missing to make it carry on.
- Clicks are only as accurate as the model's vision. Small or crowded controls are missed more often on smaller models.
- Ad-hoc builds may ask for permissions again after you move or re-sign the app.
- Always-on listening can mistake a sentence for a command when a video or call is playing. While sound plays, only "hey Peek, ..." counts.

## License

MIT
