# MPV Learning Edition

A customized, distraction-free **mpv** configuration for English learners (with Persian bilingual subtitle support), built on top of `uosc`, `thumbfast`, an offline Wiktionary/WordNet SQLite dictionary, Anki export (`genanki`), full subtitle sync controls (including a **Live Paired 2-column Subtitle Sync Studio**), and optional **on-demand AI sentence explanations**.

## Features
- **Modern UI:** `uosc` dark theme with `thumbfast` seekbar thumbnails and clean custom controls.
- **3 Learning Modes:**
  - `Cinema` (`Alt+1`) — English subtitles only, normal speed.
  - `Study` (`Alt+2`) — Dual subtitles (English + Persian).
  - `Listening` (`Alt+3`) — Subtitles hidden; reveal temporarily with `Ctrl+Shift+D` or replay with Persian via `F2`.
- **Interactive Dialogue Panel:** Click directly on any English subtitle to pause and inspect it:
  - **Word dictionary (NO AI):** Instant offline SQLite dictionary (Wiktionary + WordNet) with lightweight non-AI online fallback (Free Dictionary API + Google Translate) for rare words.
  - **Sentence translation (NO AI):** Free online Persian translation (Google Translate with MyMemory fallback) or matching secondary Persian subtitle.
  - **Explain & translate with AI (On-Demand):** Click **Explain & translate with AI** (or press `Ctrl+E`) to get a plain-English explanation, grammar/idiom tip, and natural Persian translation via **any OpenAI-compatible API** you choose. **Never called automatically**, and results are cached locally (up to 250 lines).
  - **Original film audio replay** for the exact line.
- **Subtitle Sync & Management:**
  - Shift primary (English), secondary (Persian), or **both tracks together** by `±0.1 s`, `±0.5 s`, `±1.0 s`, `±5.0 s`, **custom relative offset**, **exact delay**, or **reset to `0.00 s`**.
  - Drag subtitles with the mouse to place them anywhere, or snap top/bottom symmetrically.
  - Save resume position + subtitle track selections + delays per video.
- **Vocabulary & Anki Export:** Save lines to CSV (`F11`) or export `.apkg` Anki cards with audio clip + screenshot (`genanki`).

## Installation

### Automatic (recommended)
```bash
chmod +x install.sh
./install.sh
```
The installer auto-detects **Flatpak** (`io.mpv.Mpv`) or **native** `mpv` and **automatically backs up** any existing config first. You can also force a target:
```bash
./install.sh --flatpak
./install.sh --native
```

### Requirements
- `mpv` (Flatpak `io.mpv.Mpv` or native)
- `python3` (standard library only; `genanki` is vendored)
- `ffmpeg` (for full transcripts & Anki audio/image export)
- `zenity` (for multi-file subtitle picker & dictionary popup)
- Recommended font: `Vazirmatn` (for crisp Persian subtitles)

## AI Setup (Optional — Any OpenAI-Compatible API)
**No provider or API key is bundled.** You can use OpenAI, OpenRouter, Gemini, Groq, DeepSeek, or local Ollama (`http://localhost:11434/v1`).

1. Right-click inside mpv → **AI settings**.
2. Set your **Base URL**, **Model**, and **API key** (or export `MPV_AI_API_KEY` / `OPENAI_API_KEY`). Local `localhost` endpoints do not require an API key.
3. Optionally choose a **Reasoning effort** (omitted by default for maximum compatibility).
4. Your API key is stored locally in `mpv-learning/ai.json` with `chmod 600` (outside the config folder).

## Key Shortcuts
| Shortcut | Action |
|---|---|
| `Click English subtitle` | Open interactive dialogue panel |
| `Ctrl+E` | Explain & translate current line with AI (on demand) |
| `Ctrl+D` | Dictionary lookup (no AI) |
| `z` / `x` | English subtitle delay `-0.1 s` / `+0.1 s` |
| `Z` / `X` | English subtitle delay `-1.0 s` / `+1.0 s` |
| `Alt+z` / `Alt+x` | Persian subtitle delay `-0.5 s` / `+0.5 s` |
| `Ctrl+Alt+z` | Reset English subtitle delay |
| `Ctrl+Shift+S` | Open subtitle sync & timing menu |
| `Ctrl+Shift+O` | Add external subtitle files |
| `F1` / `v` | Toggle English subtitles |
| `F2` / `Shift+F2` | Replay with Persian / toggle continuous Persian |
| `F3` / `F4` | Previous / next dialogue |
| `F5` / `F6` / `F7` | Speed `0.8×` / `1.0×` / `0.6×` |
| `F8` / `F9` / `F10` | Replay / auto-pause / loop dialogue |
| `F11` / `F12` | Save to CSV / search transcript |
| `Alt+1` / `Alt+2` / `Alt+3` | Cinema / Study / Listening mode |

## Licenses & Credits
See `mpv/tools/SOURCES.txt`, `mpv/tools/uosc-LICENSE.LGPL`, and `mpv/tools/dictionary/` for third-party licenses.
