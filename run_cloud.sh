#!/usr/bin/env bash
set -euo pipefail

# Universal 1-command cloud GPU renderer for «МИСТЕР ПАРРИ» (native 1080x1920 Cycles -> MP4s + covers).
# Works on Lightning AI Studios (L4/T4/A10G), RunPod, Vast, Colab, Kaggle, or any Linux NVIDIA box.

WORK_ROOT="${MR_PARRY_ROOT:-$HOME/mr_parry_cloud}"
BLENDER_DIR="$WORK_ROOT/blender-4.5.5-linux-x64"
BLENDER_BIN="$BLENDER_DIR/blender"
BUNDLE_ZIP="$WORK_ROOT/mr_parry_colab_bundle.zip"
BUNDLE_DIR="$WORK_ROOT/bundle"
FRAMES_DIR="$WORK_ROOT/frames"
OUT_DIR="$WORK_ROOT/output"
SMOKE_DIR="$WORK_ROOT/smoke"

BUNDLE_URL="https://github.com/potato-nah/mr-parry-colab-render/releases/download/v1/mr_parry_colab_bundle.zip"
BLENDER_URL="https://download.blender.org/release/Blender4.5/blender-4.5.5-linux-x64.tar.xz"

mkdir -p "$WORK_ROOT" "$BUNDLE_DIR" "$FRAMES_DIR" "$OUT_DIR" "$SMOKE_DIR"

echo "=== [1/6] GPU CHECK ==="
if ! command -v nvidia-smi >/dev/null 2>&1; then
  echo "ERROR: nvidia-smi not found. Switch this Studio/instance to an NVIDIA GPU (L4 / T4 / A10G / etc.) and re-run."
  exit 1
fi
GPU_NAME="$(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader | head -n 1)"
echo "GPU: $GPU_NAME"
GPU_UPPER="$(echo "$GPU_NAME" | tr '[:lower:]' '[:upper:]')"

if [ -n "${RENDER_W:-}" ] && [ -n "${RENDER_H:-}" ] && [ -n "${RENDER_SPP:-}" ]; then
  W="$RENDER_W"; H="$RENDER_H"; SPP="$RENDER_SPP"
elif echo "$GPU_UPPER" | grep -qE "L4|A10G|A100|V100|H100|4090|5090|3090|L40"; then
  W=1080; H=1920; SPP=24
else
  W=1080; H=1920; SPP=16
fi
echo "Selected preset: ${W}x${H} @ ${SPP} spp (final MP4: 1080x1920 H.264 BT.709)"

echo "=== [2/6] INSTALL HEADLESS DEPS & BLENDER 4.5.5 LTS ==="
PKGS="libxrender1 libxi6 libxkbcommon0 libgl1 libsm6 libxxf86vm1 libxfixes3 ffmpeg wget unzip xz-utils"
if [ "$(id -u)" -eq 0 ]; then
  apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $PKGS >/dev/null
elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
  sudo apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $PKGS >/dev/null
else
  echo "Skipping apt-get (no passwordless sudo); assuming X11 libs / ffmpeg already present."
fi

python3 -m pip install -q pillow numpy opencv-python-headless

if [ ! -x "$BLENDER_BIN" ]; then
  TAR_PATH="$WORK_ROOT/blender-4.5.5-linux-x64.tar.xz"
  echo "Downloading Blender 4.5.5 LTS (~360 MB)..."
  wget -q --show-progress -O "$TAR_PATH" "$BLENDER_URL"
  echo "Extracting Blender 4.5.5 LTS..."
  tar -xf "$TAR_PATH" -C "$WORK_ROOT"
  rm -f "$TAR_PATH"
fi
"$BLENDER_BIN" --version | head -n 1

echo "=== [3/6] DOWNLOAD & VERIFY BUNDLE ==="
if [ ! -f "$BUNDLE_ZIP" ] || [ "$(stat -c%s "$BUNDLE_ZIP")" -lt 1000000 ]; then
  wget -q --show-progress -O "$BUNDLE_ZIP" "$BUNDLE_URL"
fi
if [ ! -f "$BUNDLE_DIR/build_mr_parry.py" ] || [ ! -f "$BUNDLE_DIR/make_cover.py" ]; then
  rm -rf "$BUNDLE_DIR" && mkdir -p "$BUNDLE_DIR"
  unzip -q "$BUNDLE_ZIP" -d "$BUNDLE_DIR"
fi
python3 - <<PY
from pathlib import Path
b = Path("$BUNDLE_DIR")
req = ["build_mr_parry.py","post_mr_parry.py","make_cover.py","rig_original.blend",
       "audio/timeline.json","audio/words.json","audio/mix_mr_parry.wav",
       "fonts/DelaGothicOne-400-normal.ttf","fonts/Manrope-800-normal.ttf"]
for r in req:
    assert (b / r).exists(), f"Missing {r}"
fc = len(list((b / "faces").glob("*.png")))
assert fc == 10, f"Expected 10 faces, found {fc}"
print(f"Bundle OK ({len(req)} core files + {fc} faces = 19 files)")
PY

echo "=== [4/6] 1-FRAME GPU SMOKE TEST (f757, OptiX -> CUDA+OIDN fallback) ==="
SMOKE_JPG="$SMOKE_DIR/0757.jpg"
rm -f "$SMOKE_JPG"
run_smoke() {
  local dev="$1"
  "$BLENDER_BIN" --background --python "$BUNDLE_DIR/build_mr_parry.py" -- \
    --mode full --frames 757 --width "$W" --height "$H" --samples "$SPP" \
    --device "$dev" --denoiser oidn \
    --base-dir "$BUNDLE_DIR" \
    --rig-blend "$BUNDLE_DIR/rig_original.blend" \
    --timeline-json "$BUNDLE_DIR/audio/timeline.json" \
    --faces-dir "$BUNDLE_DIR/faces" \
    --fast-out "$SMOKE_DIR" \
    --skip-save
}

DEV="optix"
if ! run_smoke optix >"$SMOKE_DIR/optix.log" 2>&1 || [ ! -f "$SMOKE_JPG" ] || [ "$(stat -c%s "$SMOKE_JPG")" -le 15000 ]; then
  echo "OptiX unavailable; falling back to CUDA + OIDN GPU..."
  rm -f "$SMOKE_JPG"
  DEV="cuda"
  run_smoke cuda >"$SMOKE_DIR/cuda.log" 2>&1
fi
[ -f "$SMOKE_JPG" ] && [ "$(stat -c%s "$SMOKE_JPG")" -gt 15000 ] || { echo "ERROR: Smoke test failed!"; tail -n 30 "$SMOKE_DIR/cuda.log" 2>/dev/null || true; exit 1; }
grep -E "RENDER DEVICE|DENOISER|RENDER f|STATS" "$SMOKE_DIR/${DEV}.log" || true
echo "Winning backend: device=$DEV, denoiser=oidn"

echo "=== [5/6] RENDER ALL 828 FRAMES (50-frame resumable chunks) ==="
python3 - <<PY
import json, subprocess, time
from pathlib import Path

bundle = Path("$BUNDLE_DIR")
frames = Path("$FRAMES_DIR")
blender = "$BLENDER_BIN"
tl = json.loads((bundle / "audio" / "timeline.json").read_text(encoding="utf-8"))
total = int(tl["total_frames"])
chunk = 50
w, h, spp, dev = "$W", "$H", "$SPP", "$DEV"

def ok(p: Path) -> bool:
    return p.exists() and p.stat().st_size > 15000

def done_count() -> int:
    return sum(1 for f in range(1, total + 1) if ok(frames / f"{f:04d}.jpg"))

t0 = time.time()
rendered = 0
for s_f in range(1, total + 1, chunk):
    e_f = min(total, s_f + chunk - 1)
    miss = [f for f in range(s_f, e_f + 1) if not ok(frames / f"{f:04d}.jpg")]
    if not miss:
        print(f"Chunk {s_f:03d}-{e_f:03d}: already complete, skipping.", flush=True)
        continue
    print(f"\n--- Chunk {s_f:03d}-{e_f:03d} ({len(miss)} frames) ---", flush=True)
    cmd = [
        blender, "--background", "--python", str(bundle / "build_mr_parry.py"), "--",
        "--mode", "full", "--start", str(s_f), "--end", str(e_f),
        "--width", w, "--height", h, "--samples", spp,
        "--device", dev, "--denoiser", "oidn",
        "--base-dir", str(bundle),
        "--rig-blend", str(bundle / "rig_original.blend"),
        "--timeline-json", str(bundle / "audio" / "timeline.json"),
        "--faces-dir", str(bundle / "faces"),
        "--fast-out", str(frames), "--skip-save",
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
    for line in proc.stdout:
        sl = line.rstrip()
        if sl.startswith("RENDER f"):
            rendered += 1
            if rendered == 1 or rendered % 10 == 0:
                d = done_count()
                rate = (time.time() - t0) / max(1, rendered)
                eta = (total - d) * rate / 60.0
                print(f"[{d}/{total} {d*100/total:.1f}%] avg={rate:.2f}s/f ETA={eta:.1f}m | {sl}", flush=True)
        elif any(k in sl for k in ("STATS", "Traceback", "Error:", "Exception")):
            print(sl, flush=True)
    rc = proc.wait()
    if rc != 0:
        raise RuntimeError(f"Chunk {s_f}-{e_f} exited {rc}")

missing = [f for f in range(1, total + 1) if not ok(frames / f"{f:04d}.jpg")]
assert not missing, f"Missing/corrupt frames: {len(missing)} ({missing[:10]})"
print(f"\nALL {total} FRAMES VERIFIED (>15 KB) in {(time.time() - t0)/60:.1f} min!", flush=True)
PY

echo "=== [6/6] POST-PROCESS, COVERS & FFPROBE QA ==="
python3 "$BUNDLE_DIR/post_mr_parry.py" \
  --frames-dir "$FRAMES_DIR" \
  --out "$OUT_DIR/mr_parry_1080x1920_master.mp4" \
  --qa-impact-sheet "$OUT_DIR/final_impact_qa.png"

python3 "$BUNDLE_DIR/post_mr_parry.py" \
  --frames-dir "$FRAMES_DIR" \
  --out "$OUT_DIR/mr_parry_1080x1920_preview.mp4" \
  --watermark

python3 "$BUNDLE_DIR/make_cover.py" \
  --frames-dir "$FRAMES_DIR" \
  --out-dir "$OUT_DIR"

for mp4 in "$OUT_DIR/mr_parry_1080x1920_master.mp4" "$OUT_DIR/mr_parry_1080x1920_preview.mp4"; do
  ffprobe -v error -show_entries format=duration,size:stream=codec_name,codec_type,width,height,r_frame_rate,channels -of default=noprint_wrappers=1 "$mp4"
done

echo ""
echo "=========================================================="
echo "DONE! Outputs saved in: $OUT_DIR"
ls -lh "$OUT_DIR"
echo "IMPORTANT: STOP/SLEEP YOUR GPU STUDIO NOW so free credits are NOT wasted!"
echo "=========================================================="
