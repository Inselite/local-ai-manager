<h1 align="center">Local AI Manager</h1>

<p align="center">
  Run local language models, watch memory use and compare engines on your Mac.<br>
  <strong>Apple Silicon</strong> · macOS 26 Tahoe or later · Swift · MIT
</p>

<p align="center">
  <strong><a href="https://github.com/Inselite/local-ai-manager/releases/latest">Download for Mac</a></strong> &nbsp;·&nbsp;
  <a href="docs/guide.md">User guide</a> &nbsp;·&nbsp;
  <a href="docs/guide.md#local-inference-benchmarks">Benchmarks</a> &nbsp;·&nbsp;
  <a href="docs/guide.md#local-chat-api">Local API</a> &nbsp;·&nbsp;
  <a href="docs/guide.md#omp-and-pi">OMP and Pi</a>
</p>

![The Running window in dark mode and the compact menu-bar panel in light mode, showing model memory, active models and Quick Load](docs/running.png)

Click the memory chip in your menu bar to see what’s loaded, start a favorite or free memory. Choose **Open Manager** to browse your models, manage engines and find the fastest configuration that passes your workload’s checks.

## Get started

1. [Download the app ZIP](https://github.com/Inselite/local-ai-manager/releases/latest), unzip it and move **Local AI Manager.app** to **Applications**. If you’re upgrading, quit the previous version first.
2. Open the app. It’s **ad-hoc signed, not notarized**. If macOS blocks it, check the release checksum and follow [Apple’s instructions](https://support.apple.com/en-us/102445) if you trust the build.
3. Click the menu-bar chip → **Open Manager**. Already have models? Open **Model Library** and click **Load**. Starting fresh? Open **Engines → Available** to install an engine first.

No model weights are bundled. You can also [build from source](#build-from-source).

## One library, multiple engines

| Model Library | Engines |
| :--- | :--- |
| [![Model Library with favorites, quantizations and model sizes](docs/library.png)](docs/library.png) | [![Available engines with install and connection controls](docs/engines.png)](docs/engines.png) |
| Find cached copies, choose a quantization and review what a deletion would actually free. | Install a runtime, opt into automatic updates or connect an existing server. |

- **Managed engines:** Ollama, MLX, Splash, Splish and separate standard and Dory2 builds of llama.cpp. [Installation and updates](docs/guide.md#engines-install-update-remove)
- **Server profiles:** Basalt, Strata, LM Studio, Rapid-MLX, oMLX, MLX-Serve, Genie and other compatible endpoints. Monitoring, launching and model controls vary by engine. [Capability table](docs/guide.md#additional-server-profiles)

## Choose a model by workload

| Benchmarks | Recommendations |
| :--- | :--- |
| [![Benchmark history with matched runs and separate content and format scores](docs/benchmarks.png)](docs/benchmarks.png) | [![Recommended configuration with task scores, timing and memory requirements](docs/recommendations.png)](docs/recommendations.png) |
| Compare answer times, memory readings and task outcomes. A correct answer in the wrong format is still a strict failure. | Choose **Performance** or **Memory Saver**. See which settings qualified, which didn’t and why. |

*Screenshots use sample data. Recommendations come from measurements on your own Mac.*

For example, to test Qwen4 looping with a compatible checkpoint and both adapters installed:

1. Open **Running → Enhancements** and choose the checkpoint and engine.
2. Select **Intelligence → All loops** to compare Off, 2× and 3× with the same context, output limit and memory settings.
3. Review the runs in **Benchmarks**. In **Recommendations**, choose a workload such as Coding, Reasoning or Tool Use. **Automatic** loading won’t substitute an untested configuration.

[Model enhancements](docs/guide.md#model-enhancements) · [Scoring and memory checks](docs/guide.md#choosing-a-measured-configuration) · [Command-line examples](docs/guide.md#local-inference-benchmarks)

## Code with OMP or Pi

Open **Running → Coding Agent…**, pick **OMP** or **Pi**, select a checkpoint and choose your project folder. Use **Best Performance**, **Memory Saver**, **Best Quality** or **Custom**. **Open in Terminal** starts the agent there. The first prompt loads the weights; five idle minutes release them.

**Live Inference** shows the running engine and version, context, reasoning, cache, loops, memory and output speed. See whether the settings match your benchmarks, were adapted to a larger context, or use defaults.

Enable **local-ai** once to keep both clients’ model lists in sync with compatible checkpoints on your Mac. Your defaults stay unchanged. Prefer an existing terminal? Use `/model` and search for `local-ai`. [Setup, CLI examples and removal](docs/guide.md#omp-and-pi)

## Privacy and local access

Benchmark history stays on your Mac and doesn’t store prompts or answers. Turn off **Settings → Include Hugging Face in searches** to keep library searches local. Downloads, engine updates and configured remote servers use the network.

The optional [local chat API](docs/guide.md#local-chat-api) listens on `127.0.0.1`. Any local process can use it without a password while it’s running. Stop it from **Running** when you’re done.

Coding agents use a separate, optional login service at `127.0.0.1:11481`. Any local app can use it without authentication. The agent runs tools with your permissions; only open projects you trust.

## Build from source

Requires Swift 6.2 or later and the macOS 26 SDK or later. No third-party Swift dependencies.

```sh
git clone https://github.com/Inselite/local-ai-manager.git
cd local-ai-manager
./scripts/build.sh
open "build/Local AI Manager.app"
```

To install in `~/Applications` and start at login, use [the installer](docs/guide.md#option-2-build-from-source) instead.

[MIT license](LICENSE) · [Report an issue](https://github.com/Inselite/local-ai-manager/issues) · [Release history](https://github.com/Inselite/local-ai-manager/releases)
