# Local AI Manager · User guide

[Overview](../README.md) · [Install](#install) · [Server profiles](#additional-server-profiles) · [Engine updates](#engines-install-update-remove) · [Storage](#where-things-are-stored) · [Benchmarks](#local-inference-benchmarks) · [Enhancements](#model-enhancements) · [Recommendations](#choosing-a-measured-configuration) · [Local API](#local-chat-api) · [OMP and Pi](#omp-and-pi)

## Getting around

Click the menu-bar memory chip for a compact memory graph, Quick Load and running-model controls. **Open Manager** opens one resizable window with a sidebar. Closing it leaves the menu-bar app and running servers alone.

Use **⌘1** Running, **⌘2** Model Library, **⌘3** Engines, **⌘4** Recommendations, **⌘5** Benchmarks, **⌘,** Settings, **⌘F** Find Models and **⌘R** Refresh. Escape cancels an open confirmation before dismissing the panel.

**Running**
- **Coding Agent…** opens [OMP or Pi in Terminal](#omp-and-pi) with a local model and project folder.
- **Enhancements…** or **Model Library → ⋯ → Model Enhancements…** opens local configuration, comparisons and the loop adapter manager. See [Model enhancements](#model-enhancements).
- Active Models combines native sessions, the local API and configured server profiles. Separate model instances stay separate. A catalog advertised by a compatible endpoint does not mean those models are loaded. Idle engines do not get placeholder rows.
- Memory totals include known local usage only. An endpoint’s aggregate is counted once; remote models and missing telemetry don’t add to local RAM. The model graph and sidebar use the same activity snapshot.
- **Load Model…** (⌘L) offers **Automatic**, which selects a measured configuration for the chosen workload and opens the local API, or **Choose Model** for direct loads, saved servers and supported local profile operations. Automatic never substitutes an untested configuration. A single-file GGUF in the Hugging Face cache can run in the managed llama.cpp build selected by its header, on an available loopback port between 8090 and 8190.
- **Local API** starts only on request. Local processes can access it without authentication. Copy its URL, cancel a request or stop the listener from Running. Unloading the API model leaves the listener available.
- Long model names slide on hover to reveal the rest; tooltips keep the full name and details.
- **Free Memory** unloads loaded Ollama models and stops the servers this panel started. If a server it didn’t start is running (a hand-run `splash serve`, or a LaunchAgent), it asks first and names it before stopping anything.
- **Live activity on each loaded model.** While a prompt is being read, Ollama rows show a progress bar with the token count, prefill rate and an estimated time left, and MLX rows show their prompt-processing percentage; Splash rows show *Reading prompt* / *Generating* with its average rates. After a turn finishes the row keeps a short summary — prompt size, how much the prefix cache reused, prefill time and output speed — so a request that re-read a whole long conversation is obvious. Tooltips add the context window, truncation, thermal state and cache details.
- **Quick Load** shows favorites and recently used models for one-click loading. Models already running or starting are excluded.

**Library**
- Every model on disk in one list, merged across Ollama, the Hugging Face cache (MLX) and Splash installs. A model stored by several backends appears once.
- Favorites (★), search, and an *Unused* filter.
- Library rows keep quantization and engine names visible beneath the model. Use **Load** for the preferred available copy, or choose an engine from **⋯**. For a single-file GGUF in the Hugging Face cache, **Load in llama.cpp** uses the matching managed build without starting Splash.
- **Context Window** in a model's ⋯ menu: engine default, presets, or a custom token count for the next panel-managed Ollama, Splash, Splish or direct llama.cpp load. See [Model context window](#model-context-window).
- **Safe delete.** Check the model, destination and estimated space reclaimed before confirming. The app blocks deletion of models it finds loaded, served or pinned by a configured server.
- Disk total that counts APFS clones once, and a warning when the same weights are stored twice.
- **Search on this Mac or include Hugging Face.** Turn off **Hugging Face** to keep searches local. When enabled, the All filter searches Hugging Face after a pause or on Return. Favorites and Unused always search locally.
- Expand a result to pick a quantization. The memory estimate compares weight size and currently loaded models against 75% of RAM; context and runtime overhead are additional. GGUF models go to Ollama (`hf.co/…` pulls) or Splash. MLX models download into the Hugging Face cache and run with `mlx_lm` / `mlx_vlm`.

**Engines**
- Ollama, Splash, Splish and MLX with their installed version, size and location, and whether a newer release is out. The sidebar counts available updates. The app checks GitHub, PyPI and Splish’s git remote twice a day, or on demand.
- **Installed** shows local software. **Available** lists other engines, their capabilities and provider websites. **Connected** shows server profiles and their current state, including disconnected profiles. Use **Add Profile…** or **Connect…** to configure a server, then **Actions** to use supported controls. The standard and Dory2 llama.cpp packages can be installed or removed separately.
- **Install** and **Update** in one click, with progress in the row. See [Engines: install, update, remove](#engines-install-update-remove).
- **Automatic Updates…** in Installed, or **Settings → Engines → Choose Engines…**. Automatic installation is off by default. Select each installation you want to maintain, then click Save.
- **Remove**, with an inline confirmation that lists what goes to the Trash, which prepared weights are deleted, and which background servers change.
- Which engine runs Splash models, when both Splash and Splish are installed.

**Recommendations and Benchmarks**
- Choose a workload and compare Performance with Memory Saver. Review measured settings and exclusions before copying a local server command. Viewing recommendations never starts a model.
- Inspect matched measurements and per-task outcomes. External chat reports stay separate from the private benchmark runs. See [Local inference benchmarks](#local-inference-benchmarks) to collect measurements.
- Settings controls Quick Load, search privacy, model variant preference and login startup.

A history of loads, unloads, downloads, deletes and engine changes is kept locally.

**Servers** lists detected installations, additional [server profiles](#additional-server-profiles) and in-progress downloads. Downloads for different backends can run together. Cancel a job by name. Interrupted operations are reported on the next launch, never replayed automatically.

## Requirements

- Apple Silicon (M1 or later) and **macOS 26 Tahoe** or later.
- At least one backend to run models. The **Engines** page can install the following:
  - [Ollama](https://ollama.com), running locally (default port 11434; see [Custom endpoints](#custom-endpoints)).
  - [Splash](https://github.com/incoai/splash): the `splash` CLI in `~/.local/bin` or Homebrew.
  - [Splish](https://github.com/publicExcess/splish), the community fork of Splash tuned for M5 GPUs: a built checkout in `~/splish` (or see [Splash and Splish](#splash-and-splish)).
  - MLX: a Python environment with `mlx-lm` (optionally `mlx-vlm`) and `huggingface_hub`. See [MLX setup](#mlx-setup).
  - [llama.cpp](#versioned-llamacpp-runtimes): standard and Dory2 builds are managed separately.

  To use another installation, see [Additional server profiles](#additional-server-profiles).

## Install

### Option 1: download the release zip

Download the **Local-AI-Manager** ZIP from [the latest release](https://github.com/Inselite/local-ai-manager/releases/latest). Unzip it and drag **Local AI Manager.app** into `/Applications`. Open it and look for the memory-chip icon in the menu bar.

The app is **ad-hoc signed, not notarized**. If macOS blocks it, verify the download against the SHA-256 in the release notes. If you trust the build, follow [Apple’s instructions](https://support.apple.com/en-us/102445) to open it from **System Settings → Privacy & Security**.

Move the app to its final location before enabling **Settings → Open at Login**. This is off by default. If you installed with `install.sh`, a LaunchAgent already handles startup; the setting shows **Managed by the installer**.

To update, quit the app and replace it with the new release. If you enabled [OMP and Pi](#omp-and-pi), unload the coding model and run the new app’s setup command below to update its login service. To remove the app, remove that service first, turn off **Open at Login**, quit, and move the app to the Trash. Your models are not touched.

### Option 2: build from source

Building requires Xcode Command Line Tools (`xcode-select --install`), **Swift 6.2 or later**, and the **macOS 26 SDK or later** ([Xcode 26 or later](https://developer.apple.com/xcode/system-requirements)). There are no third-party Swift dependencies or Xcode project.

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
./scripts/check.sh      # isolated checks, including a temporary loopback server and AppKit previews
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

## Additional server profiles

Use **Engines → Add Profile…** to monitor an endpoint or configure a supported local server. Saving a profile never launches an executable. Use **Connected → Edit…** to edit or remove a profile. For manual configuration, **⋯ → Servers → Edit Server Profiles…** opens `~/Library/Application Support/Local AI Manager/runtime_servers.json`. Save the file as plain JSON, then choose **Reload Server Profiles**. The first example connects to an existing server. The second lets you start a local executable yourself. Replace the paths with your own before using it.

```json
[
  {"id":"Strata", "engine":"strata", "endpoint":"http://127.0.0.1:8080"},
  {"id":"GGUF", "engine":"llama.cpp", "endpoint":"http://127.0.0.1:8091",
   "executable":"/opt/homebrew/bin/llama-server", "model":"/absolute/path/to/model.gguf", "context":8192}
]
```

Use unique names and distinct local ports. Basalt and Strata often both use port 8080; change one server’s port and its profile to match. Profiles never start a program at login. Stop an app-owned server before replacing its profile. A malformed file leaves the last valid profiles in place and blocks new changes until corrected.

| `engine` | What the manager can do |
|---|---|
| `basalt` | [goodmai/Basalt](https://github.com/goodmai/basalt) on Apple Silicon, not the unrelated NVIDIA product. Check current and cached models. Switch cached models on an existing local server. To launch on macOS 27+, select the `basalt` executable and an absolute local model directory. App-launched models are pinned. |
| `strata` | Monitor an existing [Strata server](https://github.com/Niko1221/Strata/blob/main/docs/TERMINAL_TELEMETRY_FIELDS.md). Use Strata’s own app or Terminal to launch, update and stop it. |
| `lmstudio`, `llmster` | List models and loaded instances through the native API. Load a cached model or unload an exact instance on a local endpoint. Optional `context` applies when loading. |
| `llama.cpp`, `ds4` | Monitor a compatible endpoint or launch `llama-server` or `ds4-server` with a local GGUF file. Optional `context` is a token count. |
| `omlx` | Monitor or launch `omlx`. Set `model` to the **directory containing the models**, not an individual file. |
| `mlx-serve` | Monitor or start the native MLX-Serve executable with a local model directory or GGUF file and optional context limit. |
| `rapid-mlx` | Monitor or start Rapid-MLX with a local MLX/safetensors folder. EmbeddingGemma 2 requires BF16 or standard affine 4-bit weights. Model downloads and telemetry are disabled. GGUF is not supported. |
| `genie` | Monitor or launch the native GPUStack Genie binary with a supported local model directory or GGUF and optional context. |
| `openai` | Monitor an explicitly configured OpenAI-compatible endpoint, including a reverse-proxy prefix or `/v1`. A model listing alone does not mean the model is loaded. |

The [runtime inventory](#debug-flags) lists other compatible server and router IDs. A detected installation does not imply a running server, support for model changes, or permission to stop it. Third-party installations and updates remain with their providers. Existing Ollama, MLX, Splash and Splish settings are separate; do not duplicate them here.

Only configure trusted local programs. Launch profiles require absolute paths and `http://127.0.0.1:PORT`. Stop and Flush can stop extra servers **only** when this manager launched them. Remote endpoints are read-only and never contribute to local memory totals. Do not include credentials in profiles; authenticated servers are not supported. Cancelling a request cannot undo changes already accepted by the server.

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

The [Splish maintainer](https://github.com/publicExcess/splish#readme) recommends Splash for new installations. Splish is on hiatus. Existing installations still work side by side:

- Run from its checkout, Splish keeps its installs in `<checkout>/install/models`, apart from Splash's
  `~/Library/Application Support/Splash/models`. The Library lists both and labels Splish copies.
  Both share the Hugging Face cache, so a model in both stores is downloaded once. The prepared
  weights in `~/Library/Caches/Splash/weights` are keyed by content, so both engines use the same
  copy as long as they prepare the same format. Splish adds small prepared copies of its draft models.
- **Load Model → Choose Model** and the Library’s **⋯** menu reuse a single cached GGUF target with llama.cpp or MLX-Serve. Drafts, projectors and split targets are not independent models. For a Splish-only target, **Load in Splash** requests its cached revision offline. This may prepare new runtime caches; it never removes the Splish copy.
- The panel's own slot uses the only engine that has a model installed, or the engine selected in
  the Engines tab (*Run Splash models with Splash / Splish*) when both have it.
- Saved LaunchAgents keep their own engine and arguments, and are startable under
  **Load Model → Choose Model**. Running `splish serve` instances appear alongside Splash,
  identified by engine and port. Both engines can run at once on different ports; starting
  another Splash/Splish configuration on the same port replaces the recognized server there.

The app looks for the checkout in `~/splish`, `~/src/splish`, `~/Developer/splish`, `~/code/splish`,
`~/projects/splish`, `~/git/splish` and `~/GitHub/splish`, or wherever you point it:

```sh
defaults write io.github.inselite.LocalAIManager splishDir ~/path/to/splish
```

## Engines: install, update, remove

Automatic updates check for new versions when enabled and about every 12 hours while the manager is open. They use the same installers as manual updates, one at a time. The manager waits for the engine to stop, for the local API to be off, and for model operations and benchmarks to finish. It never quits or opens Ollama automatically. Quit Ollama yourself to let a queued update proceed.

Only recognized installations are offered. Splish needs a clean checkout of its official upstream and an installed Metal toolchain. MLX updates only installed engine packages in the selected environment. Pinned llama.cpp builds and connected servers are not upgraded automatically. Check **Engines → Installed** for progress or failures. After a failure or interruption, use **Update** to retry the same version manually. New engine builds may require new benchmarks.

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

To make a saved MLX server available in **Load Model → Choose Model**, add it to `~/Library/Application Support/Local AI Manager/mlx_servers.json`. Running shows active instances only:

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
| Favorites, usage stats, context overrides, history, pending operation notices, MLX and additional server profiles | `~/Library/Application Support/Local AI Manager/` |
| Settings (tab, *Last 90 days*, `mlxBinDir`, `splishDir`, `splashEngine`, custom endpoints) | `defaults read io.github.inselite.LocalAIManager` |
| App log | `/tmp/local-ai-manager.log` |
| Engine install and update output, per engine | `/tmp/local-ai-manager-engine-{ollama,splash,splish,mlx}.log` |
| Splash model started from the app | LaunchAgent `io.github.inselite.LocalAIManager.splash`, log `/tmp/local-ai-manager-splash.log` |

Benchmark results and usage history stay on your Mac. The optional local API listens on loopback. Features that make network requests include:

- **your backends** — Ollama, Splash, Splish and MLX on `127.0.0.1` (or a custom `ollamaHost`), plus any endpoints you explicitly add under Servers;
- **`huggingface.co`** — Library search and model downloads. Downloads can be served from Hugging Face's own CDNs (`cdn-lfs*.huggingface.co`, Xet hosts under `*.xethub.hf.co`);
- **engine updates and installs** — the GitHub API and release downloads (`api.github.com`, `github.com`; release assets redirect to `objects.githubusercontent.com`), `pypi.org` and its download host `files.pythonhosted.org`, and Splish's git remote.

If you're logged in with `hf auth login`, your token is read from `~/.cache/huggingface/token` so gated repos work, and it is sent only to `huggingface.co`.

## Deleting models: what gets removed

- **Ollama:** through Ollama's own API (`DELETE /api/delete`). Ollama removes blobs that no other model uses.
- **Hugging Face cache / MLX:** selected model files and their snapshot links. Other files in the same repository are preserved.
- **Splash / Splish:** the install's links and resolved folder, its metadata, and the prepared copy of the weights in `~/Library/Caches/Splash/weights`, which neither engine cleans up itself. Files shared with another install (such as a draft model) are kept.

The confirm row lists what will be freed before anything happens.

## Local inference benchmarks

The command line can measure an existing checkpoint without using a running server. Use only trusted local models and engine installations. Benchmark runs never install software or download models. Separate `runtime install` and `adapter install` commands download their respective packages.

```sh
B="build/Local AI Manager.app/Contents/MacOS/LocalAIManager"
"$B" --benchmark list                          # single-GGUF Ollama tags, explicitly uncensored variants first
"$B" --benchmark inspect "$MODEL"              # metadata and estimates, no inference
"$B" --benchmark inspect "$MODEL" --context 8192 --draft "$LOCAL_DFLASH_DIR"
"$B" --benchmark run ollama "$MODEL" --rounds 5
"$B" --benchmark run llama.cpp "$MODEL" --rounds 5 --executable /opt/homebrew/bin/llama-server
"$B" --benchmark run splash "$MODEL" --draft "$LOCAL_DFLASH_DIR"
"$B" --benchmark run mlx "$LOCAL_MLX_DIRECTORY"
"$B" --benchmark compare                       # matched groups, including singletons
"$B" --benchmark history                       # individual samples
"$B" --benchmark recommend coding             # both executable exercises
"$B" --benchmark recommend retrieval --context 32768
"$B" --benchmark recommend tools --priority memory --prefer neutral
"$B" --benchmark recommend reasoning          # also: multilingual or intelligence
```

Set `MODEL` to a tag from `list` or an absolute path to a single GGUF. A name like Heretic, Apostate or Abliterated is a label, not proof of behavior or quality. Packaged Splash requires a matching local DFlash2 draft; its GPU-only results form a separate group. MLX-LM and Rapid-MLX need a local safetensors directory, not a GGUF. Rapid-MLX supports Quick only. For nonstandard installations pass `--executable` with the absolute path to `ollama`, `llama-server` or `mlx_lm.server`. Other catalog entries are not benchmark launchers. An estimate does not prove an engine supports the architecture.

### Versioned llama.cpp runtimes

```sh
"$B" --benchmark runtime install standard
"$B" --benchmark runtime install dory
"$B" --benchmark runtime list
"$B" --benchmark run llama.cpp "$DORY_GGUF" --loops 2 --suite quality --max-tokens 1024
"$B" --benchmark runtime remove dory          # move only this managed package to Trash
```

The [standard arm64 release](https://github.com/ggml-org/llama.cpp/releases/tag/b13753) and [Dory2 fork](https://github.com/shan18/llama.cpp/tree/c7a2009584dce855eb7dece379010e89f1ceb521) live side by side under Application Support → Local AI Manager → llama.cpp. Installing Dory compiles a local Metal server with CMake and Xcode Command Line Tools. Both installs verify the pinned archive before extraction. To supply the exact archive locally, add `--archive /absolute/path/to/archive.tar.gz`. Installation and removal cannot run during a benchmark. Neither changes Homebrew, login items, server profiles or model files.

`run llama.cpp` chooses the Dory build for Dory2 metadata, otherwise standard. If the matching pin is absent, it looks for an external launcher, not the opposite pin. `--executable` overrides discovery. Package contents are checked again before use. Remeasure older runs whose builds cannot be verified against the installed package.

### Model enhancements

In **Running → Enhancements…**, select an exact local checkpoint and engine. The picker inspects headers, not just names. It does not download a base model. **Load Model** starts a dedicated, manually configured session using the local API’s `local` alias. Any local application can use this unauthenticated endpoint. Clients cannot switch this session’s model or override its settings. Stop it from Running before changing configuration. Ordinary loads and automatic selection are separate.

- **Qwen4-35B-A3B GGUF** (including a compatible Ollama tag): packaged Splash 1.9.3+ needs the local DFlash2 draft. Choose Off, 2× or 3× looping, thinking effort, KV format, and automatic, resident or streamed experts. Streaming requires recognized routed tensors. The managed standard llama.cpp build can instead use an embedded MTP head; it does not accept these loop adapters.
- **Rapid-MLX 1.2.5+**: use a compatible local text snapshot. Adaptive mode requires a supported bundled Qwen4 adapter. Looping disables speculation and prefix reuse. Only compatible local MTP heads and KV formats are offered. The selected context is a request budget, not a hard MLX allocation limit.
- **Loop Adapters** downloads only the selected [Looped-Qwen4 v2.2](https://huggingface.co/sliderforthewin/Looped-Qwen4-35B-A3B) manifest and weights (about 24 MB per adapter) from Hugging Face. Verify or remove each independently. Fixed passes are opt-in and use a verified private copy; no model files are modified.
- **Run Benchmark** saves 1, 2, 3 or 5 rounds. Choose **With baseline** to compare against default KV with loops and MTP off. **All loops** tests Off, 2× and 3× in sequence with both fixed adapters installed. It keeps the selected KV format, thinking, draft, output budget and memory settings fixed. Each launch checks memory again. Cancelling keeps completed runs. Benchmarks shows the selected run alongside the latest matching loop alternatives on the same runtime build. One round is preliminary.

```sh
"$B" --benchmark adapter install 2             # also: verify, remove; pass 2 or 3
"$B" --benchmark run splash "$MODEL" --draft "$LOCAL_DFLASH_DIR" --qwen-loop 2 --kv-format int8 --thinking high --context 4096 --memory streamed --expert-cache-mib 3072 --rounds 1
"$B" --benchmark run llama.cpp "$MODEL" --speculation mtp --context 4096 --rounds 1
"$B" --benchmark run rapid-mlx "$LOCAL_MLX_DIRECTORY" --qwen-loop adaptive --rounds 1
"$B" --benchmark run splash "$MODEL" --suite intelligence --qwen-loop 2 --draft "$LOCAL_DFLASH_DIR" --thinking low --memory streamed --expert-cache-mib 2048 --rounds 2
```

### Memory planning and benchmark conditions

`inspect` recommends settings for each applicable engine. `budgetBytes` counts free pages (excluding speculative pages), file-backed pages and purgeable anonymous memory, capped by physical RAM less wired and compressed memory. It subtracts a reserve of 1/16 of RAM or 2 GiB, whichever is larger. Swap, compressed data and inactive memory are not extra capacity. Each choice shows its shortfall after reserve, the estimate at minimum context and the largest fitting context up to the request. Estimates include the draft when supplied. A missing draft is not a green light for Splash. Memory fit does not verify installation, engine version or checkpoint compatibility.

The default `--memory standard` budgets all weights. The runner never silently shortens context or changes memory mode. To use a recommendation, pass its `--context` and `--memory` to `run`. Only recognized GGUF tensors can reduce the estimate:

- `llama.cpp --memory mapped`: uses [lazy embedding rows](https://github.com/ggml-org/llama.cpp/blob/b13368/common/arg.cpp#L2678-L2707) on Qwen4, allowing 1 GiB for hot pages. This is not a hard cap. Ordinary file mapping alone does not make a model fit.
- `splash --memory streamed`: requires a draft and [expert streaming](https://github.com/incoai/splash/blob/1.8.1/docs/server.md#streamed-experts). Pass `--expert-cache-mib` to `inspect` or `run` for a 1024–16384 MiB expert store (default 4096). Large eligible embedding tables use a separate 256 MiB row cache. Splash can reject a cache below its minimum. Its Metal ceiling does not cap the entire process. Different cache sizes are grouped separately. `splashCounters` records cumulative server counters at readiness and after each response. Subtract consecutive weight reads for the request's engine-reported traffic, not device-wide physical reads.
- `splash --memory resident`: explicitly keeps every routed expert in memory with the same embedding cache. This is not the same as `standard`, which leaves placement to the engine.

The runner rechecks headroom before launch and keeps each memory mode separate from standard runs.

Each run clones the weights into a temporary private directory on the same APFS volume, verifies the selected GGUF digest against the Ollama manifest when applicable, and starts a new loopback server. It uses only the text model, without Ollama templates, projectors or saved parameters. Press Control-C to cancel. The runner checks memory headroom first and stops its own processes on cancellation, elevated pressure, serious thermal state or more than 512 MiB of additional system swap. It never flushes other sessions. System measurements include unrelated apps. Engine-reported memory, when available, is a snapshot, not peak RAM.

`--rounds` accepts 1–10 (default 5), `--context` 2048–16384 (default 2048), `--max-tokens` 96–2048 (default 512). Leave at least 1536 context tokens for prompts, e.g. `--context 4096 --max-tokens 2048`. Context is a requested capacity; MLX-LM uses the model's context and the runner checks reported counts. One cold Dutch invoice request is followed by warm rounds of invoice extraction, Swift and Python trace questions, order filtering and document lookup. Cold time includes server startup and the first request, not file preparation or hashing; the OS file cache isn't reset.

Suite 2 sends fixed prompts at temperature zero. Qwen4 uses its single-user text template with `--thinking off` (default), `low`, `high` or `xhigh`. Thinking off uses the same raw prompt across engines. For thinking on, Splash uses native chat to isolate the final channel; other engines require a closing reasoning tag in raw output. The token limit includes reasoning. A length stop never passes. First text includes reasoning, not just the final answer. A correct payload in a single Markdown fence can be flagged separately, but still fails strict scoring. Exact checks do not execute generated code or measure general coding ability. Compare correct counts before timings. Wall throughput includes prompt processing; server decode rates use server timings only and can differ in definition. Missing counters stay unavailable.

Use `--prefix isolated` on Splash to give every request a different cache salt without changing prompt bytes. The default `shared` permits reuse. `cachedPromptTokens` is reported by the server when available; `matchesColdText` compares the complete repeat with the first invoice response without saving either. Cap, effort and prefix policy are separate comparison conditions.

The last 100 completed runs are in `benchmarks-v1.json` in the app's Application Support folder. No prompts, answers or model paths are saved. Comparisons group by content digest, variant, draft, suite, context, rounds, Mac model, RAM and OS. Different conversions do not count as identical weights.

### Choosing a measured configuration

`recommend WORKLOAD` is read-only. It checks the current Mac, OS, available memory after reserve, local weights, required draft and installed benchmark launcher. It never starts a server, contacts an endpoint, unloads a session or runs inference. The JSON lists the recommendation, alternatives and exclusions, including failed tasks and any memory shortfall. No eligible result means no recommendation.

- `general` requires all seven quality exercises. `chat` checks conversation, `coding` checks Swift and Python, `swift` and `python` select one, `tools` tests the quotation workflow and `agent` requires tools and conversation. `json` checks the schema control, `invoices` also requires invoice extraction, `documents` checks the Dutch decision record, and `business` requires all three. `quick` requires all five quick tasks; `routing` selects its routing task. Quick answers never qualify as executable code or tool use.
- `intelligence` requires all seven Intelligence tasks. `reasoning` requires both scheduling and allocation; `multilingual` requires the Dutch and German tasks. Coding and tool recommendations use only the identical exercises shared by Quality and Intelligence. A failed repeat at the same configuration in either suite still disqualifies it. These workloads are also available under Recommendations and Load Model → Automatic.
- `--context` is a minimum **configured window** (default 2048), not evidence of long-prompt accuracy. For `retrieval` it selects an **exact measured input**: 8192, 32768 (default) or 65536. Memory is always checked at the full tested window, with the same output cap, loop count, cache and memory mode. A shorter window is never silently substituted.
- Every required task must pass in every recorded round for that configuration. `--priority speed` ranks by median wall time for the requested tasks per round, excluding startup. `--priority memory` minimizes the largest of the current estimate, engine-reported memory and sampled server RSS. RSS is measured at readiness and after responses; it excludes child processes. These measurements overlap and are not added together. By default a labeled uncensored variant can win within 10% of the best eligible cost. `--prefer neutral` removes that preference. A single round is preliminary, not proof of reliability.

Discovery uses single-layer Ollama tags and content-addressed Hugging Face snapshots in the local cache. Cache addresses and metadata are checked without rehashing multi-GB weights; `run` still hashes the isolated copies. Loose files and custom launchers outside discovery can have history without being available for automatic selection. Missing or unverifiable builds require a new measurement with the installed launcher. A runtime listed in the catalog without applicable benchmark results cannot win.

### Local chat API

```sh
"$B" --benchmark serve general --preset performance --port 11480 --idle-seconds 300
```

Run in the foreground. In a native client, use `http://127.0.0.1:11480/v1` with model `local`. The first chat loads the measured configuration. No usable measurement means no launch. `performance` minimizes measured time and `memory-saver` minimizes required memory, with the same preference as `recommend`. Use those model aliases to select a preset for a request. Both commands accept `--engine auto|splash|llama.cpp|mlx|ollama` and `--model-sha256 auto|FULL_DIGEST` as strict filters, not overrides of safety or evidence checks.

```sh
curl http://127.0.0.1:11480/v1/models
curl -N http://127.0.0.1:11480/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"model":"local","messages":[{"role":"user","content":"What is 27 + 15?"}],"stream":true}'
curl http://127.0.0.1:11480/v1/session -H 'Content-Type: application/json' \
  -d '{"workload":"coding","preset":"memory-saver","engine":"splash"}'
```

`GET /health` reports session state. `POST /v1/session` warms or switches the default, accepting `workload`, `preset`, `context`, `prefer`, `engine` and `model_sha256`. The previous private server is stopped before loading another; the default changes only on success. `POST /v1/cancel` cancels the current operation; `POST /v1/unload` frees an idle model immediately (send `{}` as JSON). A busy server rejects competing work. Disconnecting cancels the request. The next request can reload after an exit, cancellation, resource stop or idle timeout. No failed generation is replayed. Control-C shuts down the listener and its private child. A loaded model holds the benchmark lock; unloading releases it.

Text chat only. The selected configuration sets the output limit and reasoning policy. Tool calls are returned to the client, not executed here. The listener is unauthenticated, loopback-only and intended for trusted local applications on a single-user Mac. Any local process can use it. Do not expose it through a network proxy. The manager does not add chat content to benchmark history.

### OMP and Pi

1. Install **Local AI Manager.app** in `/Applications` or `~/Applications`. Install [OMP](https://github.com/can1357/oh-my-pi) or [Pi Coding Agent](https://github.com/earendil-works/pi/tree/main/packages/coding-agent) separately. The launcher checks `~/.local/bin`, `~/.bun/bin`, `/opt/homebrew/bin` and `/usr/local/bin`.
2. Open **Running → Coding Agent…** or **Model Library → ⋯ → Open in Coding Agent…**. Pick the client, checkpoint, preset, reasoning level if supported, and a trusted project folder.
3. On first use, select **Enable local-ai for OMP and Pi**, then **Open in Terminal**. The app remembers your selections without changing either client’s defaults.

**Which settings will run?** The launcher previews the next configuration. **Save Preset** updates that checkpoint in both clients without opening Terminal. **Open in Terminal** also saves it. Model IDs include the engine and preset. After upgrading from 0.12 or changing a preset, reopen `/model` and select the new ID. Update any commands that used the old ID.

| Preset | Selection for this checkpoint |
| --- | --- |
| Best Performance | Fastest passing median Swift and Python time. Shows **Default** if no coding benchmark qualifies. |
| Memory Saver | Lowest required memory, accounting for measured peaks. Without qualifying results, caps the agent context at 16,384 tokens. |
| Best Quality | Most additional fully passed tasks, then reliability, repeat passes and speed. Requires passing coding evidence. |
| Custom | Choose a supported engine, context and reasoning. Dory2 offers loop counts. Compatible Qwen4 builds expose memory, KV cache, DFlash2 or MTP and installed loop adapters. |

Automatic presets use passing coding measurements for the same weights, installed runtime, Mac and OS. The service keeps the larger coding-agent context and reply allowance rather than silently shrinking them to a short benchmark. **Adapted** means the benchmark verified the underlying configuration, not the current window, output limit or reasoning combination. The client can request a different reasoning level. Memory is rechecked at load time.

**What is running now?** Open **Coding Agent → Live Inference**. Both clients share one service. The panel reads the active engine, version, context, reasoning, cache, speculation, loops and memory once a second. Speed is the last measured output rate, using engine decode timing when available, otherwise completion tokens divided by request time. A dash means no valid sample yet. Changing a preset does not restart an active generation.

The login service scans for compatible local models at startup and about every three minutes, even with the manager closed. Launching from the manager also refreshes both lists. Adding or removing a supported checkpoint or engine needs no manual setup. If the last compatible model goes away, the managed entries disappear until one returns. This does **not** download weights or upgrade either CLI.

In the terminal, type `/model` and search for `local-ai`. Restart an already-open client if it still shows the old list. For command-line setup or an app upgrade, use the bundled helper (`~/Applications` for a source install):

```sh
AGENTS="/Applications/Local AI Manager.app/Contents/Resources/configure-agents"
"$AGENTS" setup
```

To list models or start directly from your project directory:

```sh
omp models local-ai
pi --list-models local-ai
# Replace ID with the model ID from the list.
omp --offline --model local-ai/ID
pi --offline --model local-ai/ID
```

The first prompt loads the selected weights. Switching checkpoints releases the old server first. Only one request runs at a time; wait for it to finish before sending work from another client. No other checkpoint or cloud model is substituted. A listed model may still need more free memory, a compatible runtime or a better tool template. Embeddings and drafts are not coding models.

The provider advertises each model’s context window and a 2,048-token reply budget. Use `/compact` before a long conversation fills the window. Thinking controls depend on the model: medium maps to low, and Muse requires reasoning even when off is requested. The client runs tools with your permissions. Review proposed edits and commands, especially when trying an unfamiliar model. `--offline` is not a network sandbox.

Setup uses a separate login service on `127.0.0.1:11481`, not the **Running** listener on 11480. Any local process can use it without authentication. Only the installed catalog is selectable; prompts cannot supply a path, executable or server URL. Idle weights unload after five minutes. To release the benchmark lock sooner, run:

```sh
curl http://127.0.0.1:11481/health
curl http://127.0.0.1:11481/v1/unload -H 'Content-Type: application/json' -d '{}'
```

To disconnect both clients and remove the login service, run `"$AGENTS" remove`. Unload before upgrading or removing the service; automatic inventory refresh does not interrupt an active generation. Setup saves private backups under `~/Library/Application Support/Local AI Manager/agents/backups/`. Changes to a managed `local-ai` entry or the service plist stop synchronization rather than overwriting your edits. Check `syncFailed` in `/health` and run the helper’s `setup` command for details.

### Testing an external engine

```sh
"$B" --benchmark external run strata 8080 "$ADVERTISED_MODEL_ID" --rounds 2
"$B" --benchmark external history
```

Use `basalt`, `strata`, `omlx` or `mlx-serve` with an already running local server and its exact model ID. Unlike `--qualify`, this sends synthetic chat requests and may cause the server to load a model. The manager does not start, reconfigure or stop that service. External chat results are separate from isolated launch recommendations: an advertised ID is not proof of the weight digest or launch settings.

### Agent readiness and retrieval

`run` defaults to `--suite quick`. Quality, Intelligence and Retrieval use packaged Splash or a recent `llama-server` with native chat, schemas, tools and rendered-token counting. These suites use synthetic data and one round by default. Splash uses a fresh cache salt per exercise. llama.cpp starts each exercise with `cache_prompt` disabled and requests reuse only within the same conversation. Actual cache hits must be reported by the server.

```sh
"$B" --benchmark run splash "$MODEL" --draft "$LOCAL_DFLASH_DIR" --memory streamed --expert-cache-mib 12288 --suite quality --thinking low --max-tokens 1024
"$B" --benchmark run splash "$MODEL" --draft "$LOCAL_DFLASH_DIR" --memory streamed --expert-cache-mib 12288 --suite retrieval
"$B" --benchmark run llama.cpp "$MODEL" --executable /opt/homebrew/bin/llama-server --suite quality --max-tokens 1024
```

For Muse Glimmer native chat use `--thinking low`, `high` or `xhigh`. Its template cannot disable reasoning and defaults to `xhigh` when effort is omitted.

Use `--loops 1` through `--loops 4` only with Dory2 GGUF weights and a [Dory2-capable llama-server](https://huggingface.co/nvidia/NVIDIA-Nemotron-Labs-Dory2.0-4B-GGUF#llamacpp). This explicitly selects per-loop KV caching and keeps loop budgets separate in history. Without this option the checkpoint determines recurrence. `inspect` also accepts `--loops` for estimating memory without loading the model.

Cache estimates use the layer-specific KV head counts in Nemotron-H MoE GGUFs. For Dory2, when its full layer pattern is available, only attention layers in the repeated block are charged again on each pass. The estimate still includes all weights and a workspace allowance for recurrent states.

- **Quality (suite 3, default context 4096)** repeats the quick invoice under a strict JSON schema, extracts a Dutch invoice and decision record, checks a two-tool quotation workflow against a local catalog and calculator, and compares the same corrected conversation with reused and fresh prefixes. A valid JSON shape is not enough: the values must match independent answers. Missing cache evidence is not a pass.
- **Coding exercises in Quality and Intelligence** ask for Swift and Python integer expressions and check each against 22 discount and rounding cases. Only a bounded arithmetic grammar is accepted. The app generates a new program from validated operations, never runs a raw reply and never invokes a shell. It uses the system Swift compiler, Python 3 and `sandbox-exec` with network access denied and writes restricted to a temporary directory. Missing tools or failed isolation are reported as unavailable, not as model failures. This tests small functions, not arbitrary repository edits.
- **Retrieval (suite 4, default context 67584)** asks for three seals near the beginning, middle and end of each synthetic dispatch ledger. The rendered input must measure exactly 8192, 32768 or 65536 tokens both before generation and in the response. The context includes separate output space. Use `inspect --context 67584` with the same model, draft and cache size to check headroom first. A smaller window is never substituted.
- **Intelligence (suite 5, CLI defaults: 4096 context, 1024 output)** tests delivery scheduling, box allocation, Dutch dispatch, German returns, the native quotation workflow and both checked coding exercises. The four new tasks use unconstrained final answers. A single fenced array or a bare comma-separated list can demonstrate correct content without passing strict JSON. A well-formed wrong array counts for format only. Ambiguous replies and length stops never earn content credit. Only strict passes qualify for recommendations.

For these suites, `record.quality` contains per-exercise verdicts, subcheck counts, elapsed times and per-turn token counts. The summary counts whole exercises, not individual fields. Times include client work, validation and, where applicable, compilation or prompt calibration. They are not streaming TTFTs. Scores are stored separately from quick runs; answers, generated programs and tool arguments are not saved in history.

## Debug flags

```sh
B="$HOME/Applications/Local AI Manager.app/Contents/MacOS/LocalAIManager"
"$B" --dump-library                  # print the Library scan and exit (read-only)
"$B" --dump-engines                  # print engine versions, available updates and what removing Splash/Splish would delete, and exit
"$B" --dump-runtimes                 # JSON catalog, detected installations and configured profile names; no server requests
"$B" --qualify ollama 11434 20      # time 20 read-only observations of one running loopback server
"$B" --window --shot out.png 4       # open as a window and save a screenshot after 4 s
"$B" --window --hidpi --shot out.png 4   # same, drawn at 2x (for README images)
"$B" --window --hf-search qwen       # open the Library tab searching for "qwen", first Hugging Face result expanded
```

`--qualify ENGINE PORT [SAMPLES]` accepts an engine ID from `--dump-runtimes`, a port on `127.0.0.1`, and 1–30 samples (default 1). It prints JSON with the first, median and 95th-percentile status times in milliseconds. It stops on the first non-ready observation and exits nonzero. It never loads models, sends prompts or searches for other ports. `reportedLoadedCount` counts only explicit reports; zero does not prove that a server with only a model catalog is idle. Ollama’s server version is checked separately and may differ from the installed app version.

## License

[MIT](../LICENSE); the release app also includes a copy in `Contents/Resources/LICENSE`. Third-party engines and model weights have their own licenses.
