# Local AI Manager

**Requires Apple Silicon (M1 or later) and macOS 26 Tahoe or later.**

A macOS menu-bar app for the local LLMs on your Mac. It shows what is loaded and how much RAM it takes, and it lets you load, favorite, download and safely delete models across **Ollama**, **MLX** and **[Splash](https://github.com/incoai/splash)** (or its M5-tuned fork **[Splish](https://github.com/publicExcess/splish)**) from one list. It also installs, updates and removes the engines themselves.

<p>
  <img src="docs/running.png" width="270" alt="Running tab: total LLM RAM, memory graph, favorites, loaded models per backend">
  <img src="docs/library.png" width="270" alt="Library tab: a search showing the matching model on disk, then Hugging Face results with one expanded to its quant picker and fit check">
  <img src="docs/engines.png" width="270" alt="Engines tab: installed version and available update for Ollama, Splash, Splish and MLX">
</p>

## What it does

Use **⌘1**, **⌘2** and **⌘3** to switch tabs, **⌘F** to find a model and **⌘R** to refresh. Escape cancels an open confirmation before dismissing the panel.

**Running**
- Total RAM used by local models, with a memory-pressure graph and the RAM, swap and compressed breakdown.
- One row per running or starting server instance, with its engine, port, size and Stop action; loaded Ollama models have Eject. Separate active instances of the same model remain visible.
- Each backend's **+** in the section header opens its load menu: models to load and saved servers to start. Stopped MLX and Splash/Splish configurations live under **+ → Saved servers**, not as duplicate model rows. Starting a saved server preserves its original launch settings; Splash/Splish alternatives on an occupied port offer **Switch to**.
- Long model names slide on hover to reveal the rest; tooltips keep the full name and details.
- **Flush** to free model memory in one click. It unloads every loaded Ollama model and stops the servers this panel started; if a server it didn't start is running (a hand-run `splash serve`, or a LaunchAgent), it asks first and names it before stopping anything.
- **Live activity on each loaded model.** While a prompt is being read, Ollama rows show a progress bar with the token count, prefill rate and an estimated time left, and MLX rows show their prompt-processing percentage; Splash rows show *Reading prompt* / *Generating* with its average rates. After a turn finishes the row keeps a short summary — prompt size, how much the prefix cache reused, prefill time and output speed — so a request that re-read a whole long conversation is obvious. Tooltips add the context window, truncation, thermal state and cache details.
- **Quick Load** shows favorites and recently used models for one-click loading. Models already running or starting are excluded.

**Library**
- Every model on disk in one list, merged across Ollama, the Hugging Face cache (MLX) and Splash installs. A model stored by several backends appears once.
- Favorites (★), search, and an *Unused* filter.
- Library rows keep quantization and engine names visible beneath the model. Use **Load** for the preferred available copy, or choose an engine from **⋯**.
- **Context Window** in a model's ⋯ menu: engine default, presets, or a custom token count for the next panel-managed Ollama, Splash or Splish load. See [Model context window](#model-context-window).
- **Safe delete.** Check the model, destination and estimated space reclaimed before confirming. The app blocks deletion of models it finds loaded, served or pinned by a configured server.
- Disk total that counts APFS clones once, and a warning when the same weights are stored twice.
- **Search on this Mac or include Hugging Face.** Turn off **Hugging Face** to keep searches local. When enabled, the All filter searches Hugging Face after a pause or on Return. Favorites and Unused always search locally.
- Expand a result to pick a quantization. The memory estimate compares weight size and currently loaded models against 75% of RAM; context and runtime overhead are additional. GGUF models go to Ollama (`hf.co/…` pulls) or Splash. MLX models download into the Hugging Face cache and run with `mlx_lm` / `mlx_vlm`.

**Engines**
- Ollama, Splash, Splish and MLX with their installed version, size and location, and whether a newer release is out. The tab shows *Engines · ↑N* when updates are waiting. It checks GitHub, PyPI and Splish's git remote twice a day, or on demand.
- **Install** and **Update** in one click, with progress in the row. See [Engines: install, update, remove](#engines-install-update-remove).
- **Remove**, with an inline confirmation that lists what goes to the Trash, which prepared weights are deleted, and which background servers change.
- Which engine runs Splash models, when both Splash and Splish are installed.

A history of loads, unloads, downloads, deletes and engine changes is kept locally.

## Requirements

- Apple Silicon (M1 or later) and **macOS 26 Tahoe** or later.
- At least one backend to run models. You can install any of them from the **Engines** tab later:
  - [Ollama](https://ollama.com), running locally (default port 11434; see [Custom endpoints](#custom-endpoints)).
  - [Splash](https://github.com/incoai/splash): the `splash` CLI in `~/.local/bin` or Homebrew.
  - [Splish](https://github.com/publicExcess/splish), the community fork of Splash tuned for M5 GPUs: a built checkout in `~/splish` (or see [Splash and Splish](#splash-and-splish)).
  - MLX: a Python environment with `mlx-lm` (optionally `mlx-vlm`) and `huggingface_hub`. See [MLX setup](#mlx-setup).

  The MLX and Splash sections only appear when that backend is installed.

## Install

### Option 1: download the release zip

Download [Local-AI-Manager-0.10.0.zip](https://github.com/Inselite/local-ai-manager/releases/download/v0.10.0/Local-AI-Manager-0.10.0.zip), unzip it, and drag **Local AI Manager.app** into `/Applications`. Open it and look for the memory-chip icon in the menu bar.

The app is **ad-hoc signed and not notarized**, so macOS will block the first launch. After trying to open it, go to **System Settings → Privacy & Security → Open Anyway**, then confirm **Open** ([Apple’s instructions](https://support.apple.com/en-us/102445)). Alternatively, remove the downloaded app's quarantine flag in Terminal:

```sh
xattr -dr com.apple.quarantine "/Applications/Local AI Manager.app"
```

To start the downloaded app at login, enable **⋯ → Open at Login**. It is off by default and uses macOS's [`SMAppService.mainApp`](https://developer.apple.com/documentation/servicemanagement/smappservice/mainapp) login item. You can also manage it in **System Settings → General → Login Items & Extensions**. The toggle is hidden and off when a Local AI Manager LaunchAgent is present, including the one created by `install.sh`, to avoid launching twice. Move the app to its final location before enabling it.

To update, quit the app and replace it with the new release. To remove it, turn off **Open at Login**, quit, and move the app to the Trash. Your models are not touched.

### Option 2: build from source

Building requires Xcode Command Line Tools (`xcode-select --install`), **Swift 6.2 or later**, and the **macOS 26 SDK or later** ([Xcode 26 or later](https://developer.apple.com/xcode/system-requirements)). The release was built with Apple Swift 6.4. There are no third-party Swift dependencies or Xcode project.

```sh
git clone https://github.com/Inselite/local-ai-manager.git
cd local-ai-manager
./scripts/install.sh
```

This builds the app, copies it to `~/Applications/Local AI Manager.app`, and adds a LaunchAgent so it starts at login and restarts if it crashes. Quitting from the menu keeps it quit until the next login. Look for the memory-chip icon in the menu bar.

To update, run `git pull` and then `./scripts/install.sh` again. To remove it, run `./scripts/uninstall.sh`; your models are not touched.

To build without installing or changing login startup:

```sh
./scripts/build.sh      # → build/Local AI Manager.app
```

The version is defined in `Resources/Info.plist` and copied into the app by `build.sh`.

## Custom endpoints

Ollama uses `http://127.0.0.1:11434` by default. Set `ollamaHost` for a custom local endpoint; an inherited `OLLAMA_HOST` also works. Menu-bar apps usually don't inherit your shell's environment, so prefer the setting:

```sh
defaults write io.github.inselite.LocalAIManager ollamaHost http://127.0.0.1:12345
```

Splash/Splish LaunchAgents are discovered by their `splash serve` or `splish serve` command, regardless of label or plist filename. Their model and port come from the command arguments. The app's own Splash and MLX slots reuse their saved ports, defaulting to 8000 and 8081. To choose different ports:

```sh
defaults write io.github.inselite.LocalAIManager splashPort -int 8002
defaults write io.github.inselite.LocalAIManager mlxPort -int 8082
```

Restart the manager after changing settings. Pick ports not used by unrelated services. The app only replaces servers it recognizes on its slot's port.

## Model context window

Choose **Library → model's ⋯ → Context Window**. The setting is saved per model, with presets from 4K to 256K and **Custom…** for a positive whole token count (`32K` and `2M` work). **Engine default** clears the override. Changing it does not restart a loaded model; it applies on the next panel-managed load.

- **Ollama:** the load request sends `options.num_ctx`. Requests from other clients can choose their own context; this does not rewrite the model or set a daemon-wide default.
- **Splash / Splish:** the panel's server gets `--max-context`. An explicit override uses the panel's own server slot rather than changing a saved LaunchAgent. **Saved servers** always retain their original arguments and limits.
- **MLX:** shown as **MLX engine-managed**. Its server has no context-window launch setting; `max-tokens` limits reply length, not the context window. An MLX copy of a model ignores the override.

The backend's native context and memory limits still apply. Splash's override can only lower its automatic limit. Larger windows can use more RAM; choosing a larger number cannot extend a model's supported context.

## MLX setup

The app needs to know which Python environment has MLX. It looks in this order:

1. The `mlxBinDir` setting:
   ```sh
   defaults write io.github.inselite.LocalAIManager mlxBinDir ~/path/to/venv/bin
   ```
2. The folder of the first server in `mlx_servers.json` (see below).
3. `~/.venv-mlx/bin`, `~/.venv/bin`, `~/mlx/bin`, or a pipx `mlx-lm` install.

To create one, click **Install** next to MLX in the Engines tab, or by hand:

```sh
python3 -m venv ~/.venv-mlx
~/.venv-mlx/bin/pip install mlx-lm mlx-vlm huggingface_hub
```

## Splash and Splish

Splish is a full fork of Splash, so you need only one of them. The app supports both, side by side:

- Run from its checkout, Splish keeps its installs in `<checkout>/install/models`, apart from Splash's
  `~/Library/Application Support/Splash/models`. The Library lists both and labels Splish copies.
  Both share the Hugging Face cache, so a model in both stores is downloaded once. The prepared
  weights in `~/Library/Caches/Splash/weights` are keyed by content, so both engines use the same
  copy as long as they prepare the same format. Splish adds small prepared copies of its draft models.
- The panel's own slot uses the only engine that has a model installed, or the engine selected in
  the Engines tab (*Run Splash models with Splash / Splish*) when both have it.
- Saved LaunchAgents keep their own engine and arguments, and are startable under
  **+ → Saved servers** in the Running tab's Splash header. Running `splish serve` instances appear alongside Splash,
  identified by engine and port. Both engines can run at once on different ports; starting
  another Splash/Splish configuration on the same port replaces the recognized server there.

The app looks for the checkout in `~/splish`, `~/src/splish`, `~/Developer/splish`, `~/code/splish`,
`~/projects/splish`, `~/git/splish` and `~/GitHub/splish`, or wherever you point it:

```sh
defaults write io.github.inselite.LocalAIManager splishDir ~/path/to/splish
```

## Engines: install, update, remove

| Engine | Install | Update | Remove (to the Trash) |
|---|---|---|---|
| Ollama | Downloads `Ollama-darwin.zip` from GitHub into `/Applications` | Same: checks that the new app is signed by Ollama (Team ID `3MU9H2V9Y9`), quits Ollama, swaps the app and starts it again. Loaded models unload. | `Ollama.app`. Models stay in `~/.ollama`. |
| Splash | Downloads the release tarball, checks its SHA-256, unpacks it to `~/splash-<version>` and writes the `splash` command in `~/.local/bin` | Same, then moves the old release folder to the Trash. Homebrew installs run `brew upgrade`. | The release folder, the `splash` command and `~/Library/Application Support/Splash` |
| Splish | `git clone` into `~/splish`, then builds it (needs Xcode; fetches the Metal toolchain if missing) | `git pull --ff-only`, then rebuilds | The checkout |
| MLX | Creates `~/.venv-mlx` with `uv` (or `python3 -m venv`) and installs `mlx-lm`, `mlx-vlm`, `huggingface_hub` | Upgrades the installed `mlx-lm`, `mlx-vlm` and `mlx` with `uv pip` or `pip` | The environment (only if it is a real venv) |

- Model files in the Hugging Face cache are never removed with an engine. Removing Splash or Splish unlinks the models in its own store and deletes the prepared weights that only it used.
- LaunchAgents that ran the removed engine are switched to the other one (Splash ↔ Splish) when it is installed. If it isn't, the confirmation warns that they will stop working.
- Independent engines can install or update concurrently, with separate progress, errors and logs. A second job for the same engine is blocked. Homebrew jobs share a lock; Splash/Splish removal also excludes work on the other engine because they share prepared weights and background-server configuration.
- Splash/Splish and MLX must stop serving before an update or removal; the row says what's in the way. Ollama updates quit and restart Ollama, unloading its models.
- Engines installed some other way (for example a custom wrapper) are shown, but not updated or removed.
- Each engine's last job output is in `/tmp/local-ai-manager-engine-{ollama,splash,splish,mlx}.log` (*Show Last Install Log* in the row's ⋯ menu). Dismissing one failed job leaves the others running.

Splash 1.3 no longer loads Splash-format "packages"; GGUF models work as before. After updating one of Splash or Splish, the two may prepare different weight formats, so switching engines can prepare the weights again.

### Your own MLX servers

Servers you want startable under **+ → Saved servers** (Running tab, MLX header) go in `~/Library/Application Support/Local AI Manager/mlx_servers.json`. Their rows appear only while they are running:

```json
[
  {
    "name": "My MLX model",
    "port": 8080,
    "binary": "~/.venv-mlx/bin/mlx_lm.server",
    "args": ["--model", "~/models/my-mlx-model", "--port", "8080"]
  }
]
```

Replace the model path with your downloaded MLX model folder (or a Hugging Face repo ID). `~` is expanded in the binary and path arguments.

The app adds its own entry (`"panel": true`, default port 8081) when you load an MLX model from the menu. It leaves hand-written entries alone.

## Where things are stored

| What | Where |
|---|---|
| Favorites, usage stats, context overrides, history, MLX servers | `~/Library/Application Support/Local AI Manager/` |
| Settings (tab, *Last 90 days*, `mlxBinDir`, `splishDir`, `splashEngine`, custom endpoints) | `defaults read io.github.inselite.LocalAIManager` |
| App log | `/tmp/local-ai-manager.log` |
| Engine install and update output, per engine | `/tmp/local-ai-manager-engine-{ollama,splash,splish,mlx}.log` |
| Splash model started from the app | LaunchAgent `io.github.inselite.LocalAIManager.splash`, log `/tmp/local-ai-manager-splash.log` |

The app has no telemetry: no analytics, no server of its own, no usage data sent anywhere. It only talks to:

- **your local backends** — Ollama, Splash, Splish and MLX on `127.0.0.1` (or a custom `ollamaHost`);
- **`huggingface.co`** — Library search and model downloads. Downloads can be served from Hugging Face's own CDNs (`cdn-lfs*.huggingface.co`, Xet hosts under `*.xethub.hf.co`);
- **engine updates and installs** — the GitHub API and release downloads (`api.github.com`, `github.com`; release assets redirect to `objects.githubusercontent.com`), `pypi.org` and its download host `files.pythonhosted.org`, and Splish's git remote.

If you're logged in with `hf auth login`, your token is read from `~/.cache/huggingface/token` so gated repos work, and it is sent only to `huggingface.co`.

## Deleting models: what gets removed

- **Ollama:** through Ollama's own API (`DELETE /api/delete`). Ollama removes blobs that no other model uses.
- **Hugging Face cache / MLX:** selected model files and their snapshot links. Other files in the same repository are preserved.
- **Splash / Splish:** the install's links and resolved folder, its metadata, and the prepared copy of the weights in `~/Library/Caches/Splash/weights`, which neither engine cleans up itself. Files shared with another install (such as a draft model) are kept.

The confirm row lists what will be freed before anything happens.

## Debug flags

```sh
B="$HOME/Applications/Local AI Manager.app/Contents/MacOS/LocalAIManager"
"$B" --dump-library                  # print the Library scan and exit (read-only)
"$B" --dump-engines                  # print engine versions, available updates and what removing Splash/Splish would delete, and exit
"$B" --window --shot out.png 4       # open as a window and save a screenshot after 4 s
"$B" --window --hidpi --shot out.png 4   # same, drawn at 2x (for README images)
"$B" --window --hf-search qwen       # open the Library tab searching for "qwen", first Hugging Face result expanded
```

## License

[MIT](LICENSE); the release app also includes a copy in `Contents/Resources/LICENSE`. Splash, Ollama and MLX are separate projects with their own licenses; this app only talks to them.
