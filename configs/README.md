# Configs

Everything here ran on one box: **AMD RX 9070 16 GB (gfx1201, RDNA4) + Ryzen 7 7800X3D + 32 GB DDR5**, Ubuntu 24.04.5,
kernel 7.0 HWE, ROCm 7.2.4 (inbox amdgpu driver). Paths are shortened to `~/...`; API keys removed.

| File | What |
|---|---|
| [strata-gyro-s-262k-vision.json](strata-gyro-s-262k-vision.json) | Strata rc2 server config: Gyro-S (TQ1_0), 262K context, KV `k8v4`, MTP, resident experts, CPU vision |
| [strata-gyro-m-131k-vision.json](strata-gyro-m-131k-vision.json) | Same for Gyro-M (TQ2_0), 131K context |
| [strata-gyro-m-196k-int8-finalist.json](strata-gyro-m-196k-int8-finalist.json) | Gyro-M tuned for 16 GB VRAM + 32 GB RAM (Oct 25): Strata main, 196K, int8 KV, `--prefill 2048`, 2 prompt checkpoints, cyrillic MTP draft vocab, `env` with the HIP tuning table, 2 GiB resident headroom, exchange rotation and sub8 |
| [strata-hip-tq-sub8.patch](strata-hip-tq-sub8.patch) | One-file patch for Niko1221/Strata main `7dd5cf18`: lets the staged trellis kernel (`tq_sub8`) run on HIP when `STRATA_TQ_SUB8=1` (upstream enables it on CUDA only) |
| [strata-qwen4-35b-512k.json](strata-qwen4-35b-512k.json) | Qwen4-35B-A3B UD-Q4_K_XL on Strata's GGUF path (Dec 5–6): 512K, int8 KV pinned in RAM (`--kv-resident`), MTP spec 3, `--resident-experts`, `STRATA_MMQ_KQ=0` |
| [qwen4-gguf-strata.sh](qwen4-gguf-strata.sh) | How that config is made and served: `prep` (40-layer trunk view of the GGUF, pack, expert profile, MTP runtime from the BF16 head) and `serve` (writes the config, starts Strata's server, a RAM/PSI/swap guard) |
| [radiance-qwen4-pi-448.yaml](radiance-qwen4-pi-448.yaml) | Qwen4-35B-A3B on Radiance 2.9.0 (Dec 13): rkcth IQ4R-v4 with DFlash2, 448K, int8 KV, n-gram table on disk, no adaptive draft window |
| [llama-server-qwen27b.sh](llama-server-qwen27b.sh) | The dense baseline: Qwen3.8-27B UD-IQ4_XS on llama.cpp (HIP), 131K, q4_0 KV |
| [qwen3.8-chat-template.jinja](qwen3.8-chat-template.jinja) | Chat template used with llama.cpp (Qwen3.8 template with `reasoning_effort` low / medium / xhigh) |
| [run-strata-systemd.sh](run-strata-systemd.sh) | How the Strata server is started: systemd transient unit with a 29 GB memory cap and swap disabled |
| [build-strata-vision.sh](build-strata-vision.sh) | Building the CPU image encoder (`strata-vision`) against agentionai's llama.cpp |

Notes on the Gyro-M finalist config:
- Engine: [Niko1221/Strata](https://github.com/Niko1221/Strata) main `7dd5cf18` + the patch, built with
  `-DSTRATA_PREFILL_MMQ=ON` (default OFF in CMake; without it the prompt's expert GEMMs run in FP16, ~35% slower),
  executable `build-mmq/strata`. `native_expert_parity` with `STRATA_TQ_SUB8=1`: 0 failures.
- It is started the same way as the others ([run-strata-systemd.sh](run-strata-systemd.sh), `MemoryMax=29G`, no swap);
  the `env` block goes to the engine process. No `"vision"` block: at 196K there is no RAM left for the CPU encoder.
- `reasoning_budget_tokens` 16384 is for medium; our xhigh runs used 24576.

Notes on the Strata configs:
- Engine: the **agentionai fork of Strata, branch `rc2`** (commit `9ff02c9`, = Strata 0.1.40.3 + the Gyro trellis types),
  built for HIP gfx1201. Models: [agentionai/Qwen3.8-Flash-Next-Gyro-GGUF](https://huggingface.co/agentionai/Qwen3.8-Flash-Next-Gyro-GGUF)
  (revision `1ada0842`). Packs built with `tools/iq_pack.py --gguf <file> --out packs/gyro-s --compat-bf16` (no `experts.bin`);
  `build/native_expert_parity --load-check` must end with `0 failures`.
- `"sampling"` in the config is only a default: the request's own values win. Our agent client sends none, so these apply.
- `reasoning_budget_tokens`: 16384 for medium effort, 24576 for xhigh (the client's `max_tokens` is 24576 / 32768, so ~8K
  always stays for the answer).
- The vision block points `"model"` at the Gyro-S GGUF even for Gyro-M on purpose: the encoder opens it vocab-only and both
  files share the vocabulary.
- `--vision` must be in the engine `args` as well as the `"vision"` block — without it the server accepts images and the
  engine refuses them (`this engine was started without --vision`).

## Qwen4-35B-A3B: how to reproduce

1. Hardware: a 16 GB RDNA4 card, 32 GB RAM, an NVMe SSD (the 11 GB per-layer embedding table is read from it on every
   request, ~50 MB each). With less RAM use a smaller window; 1M needs more than 32 GB for long sessions.
2. Engine: unpack `strata-q4-lite-0.1.74.1-linux-x86_64-hip-rx9070.tar.gz` from the
   [Niko1221/Strata v0.2.27](https://github.com/Niko1221/Strata/releases) release (we use its `strata` binary, the GGUF path)
   and check out the same tag with a Python venv for the server and tools. Set `E`, `T`, `PY` at the top of
   [qwen4-gguf-strata.sh](qwen4-gguf-strata.sh) to these paths.
3. Model: [unsloth/Qwen4-35B-A3B-GGUF](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF) UD-Q4_K_XL (two files, 34 GiB) in
   `~/models/qwen4-35b/UD-Q4_K_XL/`.
4. `qwen4-gguf-strata.sh prep` (~4 min, +25 GiB on disk: a 40-layer trunk view of the GGUF, a pack, an expert profile and
   an MTP runtime built from the downloaded BF16 MTP head).
5. `Q=Q4 CTX=524288 KVR=32768 CCM=0 XARGS="--resident-experts --prompt-cache 3" PORT=8081 qwen4-gguf-strata.sh serve`.
   It writes [strata-qwen4-35b-512k.json](strata-qwen4-35b-512k.json) with absolute paths (the JSON here shows `~`, which
   Strata does not expand inside `args`) and stops the server if RAM runs out (MemAvailable < 1 GiB, memory PSI or swap).
6. Check against our numbers: `python strata.py bench run --url http://127.0.0.1:8081 --credential-env <VAR with the key>`
   from the Strata checkout (~2 min; ours: prefill ~4.2K / 4.5K at 4K / 16K, decode ~91 / ~88).

Settings worth knowing:
- `STRATA_MMQ_KQ=0`: on gfx12 Linux Strata reads K-quant experts on MMQ by default, which per its docs (`docs/DETAILS.md`,
  R9700) is 10–17% faster on prompts but rounds differently (KL ~0.03 vs the FP16 path, twice the whole gap we measured
  against llama.cpp). We keep it off; MMQ on is not measured here.
- No rope scaling: Qwen4 is 1,048,576 tokens native; Strata's "trained context 262144" warning is wrong for it.
- The client must send `reasoning_content` back with each assistant turn, or Strata cannot continue the cached
  conversation (linear-attention state is reused only on an exact continuation). Pi does.
- `HIP_VISIBLE_DEVICES=0` assumes the integrated GPU is hidden (ours is off in the BIOS).
