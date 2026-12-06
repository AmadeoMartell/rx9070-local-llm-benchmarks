#!/bin/bash
# Qwen4-35B-A3B Unsloth GGUF on Strata's GGUF path (`strata` from the q4-lite 0.1.74.1 package), behind Strata v0.2.27 serve.
#   Our 512K profile (= strata-qwen4-35b-512k.json): Q=Q4 CTX=524288 KVR=32768 CCM=0 XARGS="--resident-experts --prompt-cache 3" PORT=8081 qwen4-gguf-strata.sh serve
#   T = a checkout of Niko1221/Strata v0.2.27 (`terminal/`, serve + tools), PY = its venv; E = the unpacked strata-q4-lite-0.1.74.1-hip-rx9070 package.
#   qwen4-gguf-strata.sh prep|serve     env: Q=Q4|Q5 CTX MTP=on|off SPEC=3 KVR=(empty|32768) RES=512 MMQ=0|1 CCM=2048 (conversation cache MiB, RAM) XARGS (extra engine flags) PORT=8091 KEY (API key)
# No --rope-scaling: Qwen4 is 1,048,576 native (official card README.md:67, GGUF context_length); Strata's 'trained context 262144' warning is wrong for it.
# prep: trunk40 view (setup.py:11420-11427 chain), pack, uniform expert profile, MTP runtime (BF16 fetch -> q8_0 -> mtp-rt).
# MMQ default 0: on gfx12 the K-quant experts otherwise go through MMQ (KL ~0.03, docs/DETAILS.md:1227) = a quality lever, user decides.
# Guard: stops the server when MemAvailable < 1 GiB, memory PSI full avg10 > 10% for 5 samples (~10 s), or swap grows > 4 GiB (05.12: absolute 2 GiB floor tripped at 512K with no real pressure). Logs ~/strata-q4/runs/<stamp>-gguf-<Q>/.
set -euo pipefail
Q=${Q:-Q4}; CTX=${CTX:-262144}; MTP=${MTP:-on}; SPEC=${SPEC:-3}; KVR=${KVR:-}; RES=${RES:-512}; MMQ=${MMQ:-0}
H=$HOME; E=${E:-$H/strata-q4/0.1.74.1}; T=$H/src/strata-0227/terminal; PY=$H/src/strata-027/.venv/bin/python
S1=$H/models/qwen4-35b/UD-${Q}_K_XL/Qwen4-35B-A3B-UD-${Q}_K_XL-00001-of-00002.gguf; S2=${S1/00001-of/00002-of}
G=$H/models/qwen4-gguf-strata; TR=$G/trunk40-$Q.gguf; PK=$G/pack-$Q; PF=$G/expert-profile-40x256.bin; RT=$G/mtp-rt
mkdir -p $G; cd $T
if [ "${1:-}" = prep ]; then
  [ -s $TR ] || $PY tools/qwen4_split_gguf.py --gguf $S1 --out $TR </dev/null
  [ -f $PK/native_experts.txt ] || $PY tools/iq_pack.py --gguf $TR --out $PK --compat-bf16 </dev/null
  [ -f $PF ] || $PY -c "from strata_control import qwen4_family as f; f.write_uniform_profile('$PF')" </dev/null
  if [ ! -f $RT/dense.bin ]; then
    W=$G/mtp-bf16; mkdir -p $W
    R=$($PY -c "from strata_control import qwen4_family as f; print(f'https://huggingface.co/{f.MTP_REPO}/resolve/{f.HF_REVISION}/')" </dev/null)
    $PY tools/mtp_fetch.py fetch --out $W --repo $R </dev/null
    $PY tools/mtp_pack.py --src $W --experts q8_0 --out $W/mtp-q8_0.gguf </dev/null
    $PY tools/mtp_rt.py --gguf $W/mtp-q8_0.gguf --out $RT </dev/null && rm -rf $W
  fi
  ls -la $G $PK | head -30; exit 0
fi
D=$H/strata-q4/runs/$(date +%m%d-%H%M%S)-gguf-$Q; mkdir -p $D; ln -sfn $D $H/strata-q4/runs/current
SP='"--spec", "2"'; [ "$MTP" = on ] && SP="\"--mtp\", \"$RT\", \"--spec\", \"$SPEC\", \"--spec-min-p\", \"0.5\""
AK=""; NOKEY=--no-api-key; [ -n "${KEY:-}" ] && { AK=" \"api_key\": \"$KEY\","; NOKEY=; }   # KEY: serve with an API key (prod port)
KR=""; [ -n "$KVR" ] && KR=", \"--kv-resident\", \"$KVR\""
for w in ${XARGS:-}; do KR="$KR, \"$w\""; done   # extra engine flags, e.g. XARGS="--resident-experts --prompt-cache 3"
cat > $D/cfg.json <<EOF
{"exe": "$E/strata", "arch": "qwen4exp_q4_lite", "backend": "hip", "model_name": "qwen4-35b-a3b-ud-q4_k_xl",
 "args": ["--pack", "$PK", "--native", "$TR", "--native-dense-gguf", "$TR", "--ple-gguf", "$S2", "--expert-profile", "$PF",
  "--expert-cache", "auto", "--prefill", "4096", "--vram-reserve-mib", "$RES", "--kv", "int8", $SP, "--max-context", "$CTX"$KR,
  "--conversation-cache-mib", "${CCM:-2048}"],
 "cwd": "$E", "tokenizer": "$PK/tokenizer", "log": "$D/engine.log", "host": "127.0.0.1", "port": ${PORT:-8091},$AK
 "env": {"HIP_VISIBLE_DEVICES": "0", "STRATA_MTP_PREFILL_SYNC": "1", "STRATA_MMQ_KQ": "$MMQ"}}
EOF
python3 -c "import json; json.load(open('$D/cfg.json'))" || { echo "bad cfg.json" >&2; exit 2; }
$PY -m serve.server --engine strata --config $D/cfg.json --host 127.0.0.1 --port ${PORT:-8091} $NOKEY > $D/server.log 2>&1 &
P=$!; W0=$(awk '/SwapTotal/{t=$2}/SwapFree/{f=$2}END{print t-f}' /proc/meminfo)
echo "time memavail_kb swap_used_kb vram_used_b psi_full_avg10" > $D/mon.txt
while kill -0 $P 2>/dev/null; do
  MA=$(awk '/MemAvailable/{print $2}' /proc/meminfo); SW=$(awk '/SwapTotal/{t=$2}/SwapFree/{f=$2}END{print t-f}' /proc/meminfo)
  echo "$(date +%T) $MA $SW $(cat /sys/class/drm/card*/device/mem_info_vram_used 2>/dev/null | sort -n | tail -1) $(awk '/^full/{split($2,a,"="); print a[2]}' /proc/pressure/memory)" >> $D/mon.txt
  PF=$(awk '/^full/{split($2,a,"="); print int(a[2])}' /proc/pressure/memory)
  [ $PF -gt 10 ] && PN=$((${PN:-0}+1)) || PN=0   # sustained pressure only: a 1-2 s PSI spike while experts load is normal (05.12)
  if [ $MA -lt 1048576 ] || [ $PN -ge 5 ] || [ $((SW-W0)) -gt 4194304 ]; then echo "$(date +%T) GUARD TRIP memavail=$MA psi_full=$PF swap=$SW" >> $D/mon.txt; kill $P; sleep 5; pkill -f "$E/strata --serve" || true; break; fi
  sleep 2
done
wait $P || true; echo "$(date +%T) exit" >> $D/mon.txt
