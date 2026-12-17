# Qwen4-35B-A3B · Apple Silicon · Splash

[Qwen4-35B-A3B](https://huggingface.co/Qwen/Qwen4-35B-A3B) on a 48 GB Mac, served by [Splash](https://github.com/incoai/splash) with the [DFlash 2](https://huggingface.co/incoai/Qwen4-35B-A3B-DFlash2) draft: eight concurrent requests, a 256K context cap each, vision enabled.

| Measured on a MacBook Pro (M5 Pro, 20-core GPU, 48 GB) | |
|---|---|
| Decode, one stream | 125.1 tok/s on prose, 159.6 tok/s on code |
| Decode, four streams | 287.5 tok/s on prose, 360.2 tok/s on code, all streams together |
| Decode, eight streams | 388.6 tok/s on prose, 452.9 tok/s on code, all streams together |
| Prefill | 2,874–2,966 tok/s at 1K–4K prompt tokens; 2,208 tok/s at 260K |
| Memory | a 36 GiB budget: 25.51 GiB fixed, 10.18 GiB of KV for 1,708,032 NVFP4 tokens |
| Vision | on: text, image and PDF inputs through the BF16 projector |

Measured on a MacBook Pro (M5 Pro, 20-core GPU, 48 GB) on 2026-12-18 with Splash 1.8.2 and SparkDash 2.91.0. See [Performance](#performance), [Benchmark](#benchmark), and [Limits](#limits).

## Quick start

```bash
./scripts/bootstrap.sh
```

This checks the machine, installs Splash through Homebrew when needed, downloads the pinned weights (about 37 GB the first time), verifies every file's sha256, and starts the server. It is safe to re-run.

- **Server:** loopback-only by default; it serves the OpenAI-compatible API under `/v1` (Chat Completions, Responses and Completions). Anthropic Messages works too. Model name `qwen4-35b-a3b`; the API key is created on first start in `~/.config/qwen4-35b-a3b-splash/splash.key` and never printed.
- **Commands:** `./scripts/status.sh` shows the memory plan, `./scripts/probe.sh` runs three API checks (reasoning, reasoning effort none, tool call), and `./scripts/stop.sh` stops the server.
- **Settings:** copy `config/profile.example.json` to `config/profile.json` to change them; that file is never committed. See [SECURITY.md](SECURITY.md) for the bind policy.

## Requirements

- macOS 26.4 or later, an Apple M3 or newer, 48 GB of unified memory (the only measured tier), `python3`, and Homebrew.
- Splash 1.8.2, installed by `bootstrap`. Every number here was measured on it; `bootstrap` and `start` refuse other versions unless `SPLASH_ALLOW_UNTESTED=1` is set.
- One Splash model at a time: stop any other Splash server before starting this one.

## Configuration

| Setting | Value |
|---|---|
| Model | `unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M` at a pinned revision (two GGUF slices plus the BF16 vision projector) |
| Draft | `incoai/Qwen4-35B-A3B-DFlash2` at a pinned revision, for speculative decoding |
| Context | 262,144 tokens (256K) per request; the model's native window is 1,048,576 |
| Concurrency | 8 requests at once; further requests wait in the queue (32 entries) |
| Memory | `--max-memory 36G`, with NVFP4 KV and bf16 activations |
| Vision | on (`mmproj-BF16.gguf`); text, image and PDF inputs, with image encoding using temporary scratch |
| Cache | the prefix cache persists across restarts (up to 32 GiB on SSD); weights stay loaded between requests |

Splash's [suggested-models list](https://github.com/incoai/splash/blob/main/install/suggested-models.tsv) ranks `unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M` first for this model and recommends the GGUF for long reasoning; the MLX 4-bit conversion looped in [Splash's long-reasoning tests](https://github.com/incoai/splash/blob/main/docs/models.md). The second GGUF slice is the 10.7 GiB PLE table, streamed from SSD through a 200 MiB row cache; the DFlash 2 draft is 0.79 GB and pinned explicitly.

## Memory and context

The serving configuration is **8 concurrent requests with a 262,144-token (256K) context cap each**. After 25.51 GiB of fixed runtime (including the 0.84 GiB BF16 vision projector), one 10.18 GiB pool serves requests and the prefix cache at 1,708,032 tokens (6,400 bytes each: 10 attention layers, NVFP4 4-bit KV, BF16 block index keys). Splash reports `maximum_batch_width: 8`, `concurrent_requests: 8`, and `default_lanes_context_tokens: 0`.

256K is a cap, not a preallocation: pages are allocated on demand and shared with the prefix cache. Only if all eight requests sat at the full 256K cap would they need 2,097,152 tokens — 389,120 more than the pool; that excess spills to the SSD cache, and Splash evicts cached prefixes before queuing requests.

A 48 GB Mac on macOS 26.4 reports a 37.44 GiB recommended GPU working set and a 36.44 GiB automatic budget, so the explicit `36G` governs; [`results/status-default-wired-limit.json`](results/status-default-wired-limit.json) records the plan. If macOS refuses memory first ([incoai/splash#856](https://github.com/incoai/splash/issues/856)), keep `--max-memory` below the ceiling.

## Performance

Measured on 2026-12-18 with sparkDash 2.91.0 against the vision-enabled configuration above, using text-only prompts. Every figure, with the per-run values behind it, is in [`results/sparkdash-2026-12-18.json`](results/sparkdash-2026-12-18.json). The sanitized `/status` snapshot is in [`results/status-default-wired-limit.json`](results/status-default-wired-limit.json).

**Decode**, tok/s, mean of 3 sparkDash jobs. SparkDash settings: temperature 0.7, thinking on; every stream generates exactly 400 tokens, reasoning included:

| Parallel requests | Prose per stream | Prose total | Code per stream | Code total |
|---:|---:|---:|---:|---:|
| 1 | 125.1 | 125.1 | 159.6 | 159.6 |
| 2 | 91.9 | 180.2 | 135.3 | 225.9 |
| 3 | 83.6 | 235.7 | 115.6 | 301.5 |
| 4 | 78.6 | 287.5 | 101.2 | 360.2 |
| 5 | 63.1 | 298.3 | 84.4 | 383.4 |
| 6 | 62.3 | 344.8 | 81.9 | 412.5 |
| 8 | 52.4 | 388.6 | 67.1 | 452.9 |

**Prefill**, single stream, cold prompts:

| Prompt tokens | Prefill | Time to first token |
|---:|---:|---:|
| 1,075 | 2,874.1 | 0.41 s |
| 2,094 | 2,965.7 | 0.73 s |
| 4,147 | 2,954.4 | 1.45 s |
| 8,241 | 2,865.7 | 2.92 s |
| 16,436 | 2,747.4 | 6.05 s |
| 32,817 | 2,608.5 | 12.67 s |
| 65,586 | 2,495.4 | 26.43 s |
| 131,120 | 2,364.0 | 55.68 s |
| 260,050 | 2,207.5 | 118.19 s |

- Eight streams decode at 3.1 times one stream on prose and 2.8 times on code; four streams reach 2.3 times on both. Mean time to first token is 56 ms (prose) and 74 ms (code) at one lane, 150 ms and 187 ms at four, and 189 ms and 213 ms at eight.
- Reasoning was on: SparkDash reported 400 reasoning chunks at the median at every concurrency; some streams ended reasoning early (minimum 373 for prose at eight streams, 117 for code at four). Completion tokens include reasoning. The 260K prompt was one sample.

## Benchmark

The benchmark is [sparkDash](https://github.com/MiaAI-Lab/sparkDash) 2.91.0 by Mia's AI Lab, run through its API against this serving configuration. This repo contains no benchmark code; [`results/sparkdash-2026-12-18.json`](results/sparkdash-2026-12-18.json) holds the settings, job IDs and per-run data.

- **Decode:** three jobs per prompt type (prose and code) at concurrencies 1, 2, 3, 4, 5, 6 and 8. Each job runs one warm-up, then waves of identical streams at each concurrency, each with `max_tokens: 400`, `min_tokens: 400`, `ignore_eos: true`, `temperature: 0.7`, `top_p: 1`, `thinking: true` and `stream: true`.
- **Prefill and definitions:** one job, single stream, context targets 1K–260K (three samples to 32K, two at 65K and 131K, one at 260K) using SparkDash's unique prompt prefix; method is server timing with zero cached tokens. SparkDash's own definitions: decode rate is `completion_tokens - 1` over client first-to-last token time; wave total is all completion tokens over the earliest-first to latest-last window; prefill is prompt tokens over the server's own prompt time. Fixed decode prompts repeat across waves, so cache hits can affect later waves. All requests completed; no spill was observed.

## Limits

- One machine and one Splash version; figures come from sparkDash 2.91.0, with no independent harness. Decode uses SparkDash's fixed prose and code prompts at 400 tokens, temperature 0.7 and thinking on, so draft acceptance and speed will vary.
- The decode and prefill tables use text-only prompts. Vision is enabled on the server, but image and PDF request latency was not benchmarked; one 224×224 image round-trip was checked.
- The 8-lane plan serves the full 1M context, but a load approaching the 1.71M-token pool spills KV to SSD; long 8-agent sessions were not soak-tested. The committed example profile stays loopback-only and `validate.sh` enforces it.

## Install notes

- **The first run downloads about 37 GB** anonymously unless `HF_TOKEN` is set (two GGUF slices, 23.66 + 11.52 GB; BF16 vision projector 0.90 GB; draft 0.79 GB). Splash has no install command, so `bootstrap` runs one online start, stops it, verifies recorded pins and every file's sha256, then starts offline.
- **Later starts are offline.** The draft model and revision are pinned explicitly with `--draft-model` and `--draft-revision`, so the selection hash includes them.

### Troubleshooting

- **`401 … Repository Not Found` during install.** Splash sends the saved `hf auth login` token; an expired token turns a public fetch into a 401. Unless `HF_TOKEN` is set, the scripts download anonymously; `hf auth login` renews it.
- **Greedy or seeded answers differ between runs.** That is `--verify-rows auto`; set `"verifyRows": "all"` in `config/profile.json` to make them repeat.
- **Another Splash server is already using the configured endpoint.** Only one model fits in 48 GB at a time; stop the other server first.

## Repository layout

```
.github/   validate workflow
scripts/   bootstrap, start, stop, status, probe, validate, common
config/    profile.example.json: pins, sizes, sha256 values and launch flags
results/   sparkdash-2026-12-18.json and status-default-wired-limit.json
```

`./scripts/validate.sh` is what CI runs: script syntax, JSON validity, profile invariants, the README tables against the results file, and forbidden content.

## Credits

- **Qwen4-35B-A3B** by Qwen, Apache-2.0. This repo serves the Unsloth GGUF quantization and redistributes no weights; see the model and GGUF cards for their terms.
- **Splash** and the **DFlash 2** draft are by [Inco AI](https://inco.ai), Apache-2.0. As the draft's card asks, cite [DFlash 2: Keep Drafting Parallel](https://inco.ai/blog/dflash2/) and *DFlash: Block Diffusion for Flash Speculative Decoding* by Jian Chen, Yesheng Liang and Zhijian Liu ([arXiv 2602.06036](https://arxiv.org/abs/2602.06036)).
- The benchmark was measured with [sparkDash](https://github.com/MiaAI-Lab/sparkDash) 2.91.0 by Mia's AI Lab, Apache-2.0.

This project is not affiliated with or endorsed by Qwen or Inco AI.

## License

[MIT](LICENSE) for repository material. Model weights, draft weights and Splash keep their upstream terms; this repo redistributes none of them.
