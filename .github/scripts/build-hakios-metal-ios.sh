#!/usr/bin/env bash
# Cross-build Mesa 25.0.7 compiler archives (libair.a + freedreno ir3/nir/fdl/util, NO gallium/vulkan/DRM)
# and device/kits/HakiosMetal (A610 + NativeAdreno + Mesa compiler) for arm64-apple-ios17.0 (-mcpu=cortex-a73).
# Run from the UniXNU checkout root after prepare-gpu-inputs.sh has prepared .cache/mesa-tools and .cache/mesa-venv.
set -euo pipefail

ROOT=$(pwd)
HM="$ROOT/device/kits/HakiosMetal"
MESA_VERSION=25.0.7
MESA_SHA256=592272df3cf01e85e7db300c449df5061092574d099da275d19e97ef0510f8a6
MESA_SRC="$ROOT/.cache/mesa-hakios-src/mesa-$MESA_VERSION"
MESA_BUILD="$ROOT/build/mesa-hakios-ios"
OUT="$ROOT/build/hakios-metal"

[ -d "$HM/air" ] || { echo "::error::device/kits/HakiosMetal/air not found"; exit 1; }
export PATH="$ROOT/.cache/mesa-tools/bin:$ROOT/.cache/mesa-venv/bin:$PATH"

# 1. Prepare patched Mesa 25.0.7 source (skipped if restored from cache with matching patch hash)
PATCH_HASH=$(cat "$0" "$HM"/air/*.patch "$HM"/air/*.c "$HM"/air/*.h "$HM"/air/meson.build | shasum -a 256 | awk '{print $1}')
if [ ! -d "$MESA_SRC" ] || [ "$(cat "$ROOT/.cache/mesa-hakios-src/.patch-hash" 2>/dev/null || true)" != "$PATCH_HASH" ]; then
  rm -rf "$ROOT/.cache/mesa-hakios-src" "$MESA_BUILD"
  mkdir -p "$ROOT/.cache/mesa-hakios-src"
  TAR="$ROOT/.cache/mesa-hakios-src/mesa-$MESA_VERSION.tar.xz"
  curl -fsSL --retry 3 "https://archive.mesa3d.org/mesa-$MESA_VERSION.tar.xz" -o "$TAR"
  echo "$MESA_SHA256  $TAR" | shasum -a 256 -c -
  tar -xf "$TAR" -C "$ROOT/.cache/mesa-hakios-src"
  rm -f "$TAR"
  for p in "$HM/air/air-frontend.patch" "$HM/air/air-ir3.patch" "$HM/air/ir3-round-default.patch" \
           "$HM/air/ir3-shift-split.patch" "$HM/air/ir3-ssbo-subdword.patch"; do
    patch -s --no-backup-if-mismatch -d "$MESA_SRC" -p1 < "$p"
    echo "hakios-mesa patch: $(basename "$p")"
  done
  rm -rf "$MESA_SRC/src/compiler/air"
  mkdir -p "$MESA_SRC/src/compiler/air"
  cp "$HM"/air/*.c "$HM"/air/*.h "$HM"/air/meson.build "$MESA_SRC/src/compiler/air/"
  python3 - "$MESA_SRC/src/freedreno/ir3/ir3_disk_cache.c" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
t = p.read_text()
old = "   if (ir3_shader_debug & IR3_DBG_NOCACHE)\n      return;\n"
end = "   compiler->disk_cache = disk_cache_create(renderer, timestamp, driver_flags);\n}"
assert t.count(old) == 1 and t.count(end) == 1, 'ir3_disk_cache_init anchors not found'
t = t.replace(old, old + "\n#ifdef __APPLE__\n   (void)compiler;\n   return;\n#else\n", 1)
t = t.replace(end, "   compiler->disk_cache = disk_cache_create(renderer, timestamp, driver_flags);\n#endif\n}", 1)
p.write_text(t)
print('hakios-mesa patch: ir3_disk_cache.c __APPLE__ #else/#endif guard')
PY
  echo "$PATCH_HASH" > "$ROOT/.cache/mesa-hakios-src/.patch-hash"
fi

# 2. Configure & build Mesa 25.0.7 compiler archives for arm64-apple-ios17.0 (-mcpu=cortex-a73, ARMv8.0 no LSE)
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CC_IOS=$(xcrun --sdk iphoneos --find clang)
CXX_IOS=$(xcrun --sdk iphoneos --find clang++)
AR_IOS=$(xcrun --sdk iphoneos --find ar)
STRIP_IOS=$(xcrun --sdk iphoneos --find strip)
mkdir -p "$ROOT/build" "$OUT"
CROSS="$ROOT/build/mesa-hakios-ios.cross"

python3 - "$CROSS" "$CC_IOS" "$CXX_IOS" "$AR_IOS" "$STRIP_IOS" "$SDK" <<'PY'
import pathlib, sys
cross, cc, cxx, ar, strip, sdk = sys.argv[1:]
flags = ['-target', 'arm64-apple-ios17.0', '-mcpu=cortex-a73', '-isysroot', sdk, '-fstack-protector-strong']
text = (
    "[binaries]\n"
    f"c = {cc!r}\n"
    f"cpp = {cxx!r}\n"
    f"objc = {cc!r}\n"
    f"ar = {ar!r}\n"
    f"strip = {strip!r}\n"
    "pkg-config = '/usr/bin/false'\n"
    "[host_machine]\n"
    "system = 'darwin'\n"
    "subsystem = 'ios'\n"
    "cpu_family = 'aarch64'\n"
    "cpu = 'arm64'\n"
    "endian = 'little'\n"
    "[properties]\n"
    "needs_exe_wrapper = true\n"
    "[built-in options]\n"
) + "".join(f"{k} = {flags!r}\n" for k in ('c_args', 'cpp_args', 'objc_args', 'c_link_args', 'cpp_link_args', 'objc_link_args'))
pathlib.Path(cross).write_text(text)
PY

MESON_OPTS=(
  --cross-file "$CROSS"
  --wrap-mode=nodownload
  --buildtype=release
  -Db_ndebug=true
  -Dplatforms=
  -Dgallium-drivers=
  -Dvulkan-drivers=
  -Dfreedreno-kmds=
  -Dtools=freedreno
  -Dglx=disabled
  -Degl=disabled
  -Dgbm=disabled
  -Dopengl=false
  -Dgles1=disabled
  -Dgles2=disabled
  -Dllvm=disabled
  -Dshared-glapi=disabled
  -Dshader-cache=disabled
  -Dvalgrind=disabled
  -Dlibunwind=disabled
  -Dglvnd=disabled
  -Dvideo-codecs=
  -Dxmlconfig=disabled
  -Dexpat=disabled
  -Dzstd=disabled
  -Dlmsensors=disabled
  -Dbuild-tests=false
)

if [ ! -f "$MESA_BUILD/build.ninja" ]; then
  if ! meson setup "$MESA_BUILD" "$MESA_SRC" "${MESON_OPTS[@]}" > "$ROOT/.cache/mesa-hakios-ios-configure.log" 2>&1; then
    tail -n 60 "$ROOT/.cache/mesa-hakios-ios-configure.log"
    exit 1
  fi
fi

ARCHIVES=(
  src/compiler/air/libair.a
  src/freedreno/ir3/libfreedreno_ir3.a
  src/freedreno/isa/libir3encode.a
  src/freedreno/isa/libir3decode.a
  src/compiler/isaspec/libisaspec.a
  src/compiler/nir/libnir.a
  src/compiler/libcompiler.a
  src/freedreno/fdl/libfreedreno_layout.a
  src/freedreno/common/libfreedreno_common.a
  src/util/libmesa_util.a
  src/util/blake3/libblake3.a
  src/c11/impl/libmesa_util_c11.a
)
if grep -q 'src/util/libmesa_util_sse41.a' "$MESA_BUILD/build.ninja"; then
  ARCHIVES+=(src/util/libmesa_util_sse41.a)
fi

if ! ninja -C "$MESA_BUILD" -j"$(sysctl -n hw.ncpu)" "${ARCHIVES[@]}" > "$ROOT/.cache/mesa-hakios-ios-build.log" 2>&1; then
  tail -n 80 "$ROOT/.cache/mesa-hakios-ios-build.log"
  exit 1
fi

FULL_ARCHIVES=()
for a in "${ARCHIVES[@]}"; do
  if ar t "$MESA_BUILD/$a" 2>/dev/null | grep -q '\.o$'; then
    FULL_ARCHIVES+=("$MESA_BUILD/$a")
  else
    echo "skip empty archive: $a"
  fi
done
xcrun libtool -static -o "$OUT/libair_ir3.a" "${FULL_ARCHIVES[@]}"
echo "PASS: libair_ir3.a ($(stat -f %z "$OUT/libair_ir3.a") bytes)"

# 3. Compile HakiosMetal (A610 + NativeAdreno + Mesa compiler) into libhakios-metal.a
CACHE_BUILD=$(cat "$HM"/src/compiler.cpp "$HM"/include/hakios-metal/a6xx.hpp "$OUT/libair_ir3.a" | shasum -a 256 | cut -c1-24)
python3 - "$HM" "$MESA_SRC" "$MESA_BUILD" "$OUT" "$CXX_IOS" "$SDK" "$CACHE_BUILD" <<'PY'
import json, pathlib, shlex, subprocess, sys
hm, mesa_src, mesa_build, out, cxx, sdk, cache_build = [pathlib.Path(x) if i < 4 else x for i, x in enumerate(sys.argv[1:])]

cc_db = json.loads((mesa_build / 'compile_commands.json').read_text())
entry = next((e for e in cc_db if e.get('output', '').endswith('ir3.c.o') or e.get('file', '').endswith('/ir3.c')), None)
assert entry is not None, 'ir3.c entry not found in compile_commands.json'
mesa_defs = [tok for tok in shlex.split(entry['command']) if tok.startswith('-D')]
assert mesa_defs, 'empty mesa_defs'
print('extracted iOS Mesa -D flags from compile_commands.json:', len(mesa_defs))

mesa_inc = [
    '-isystem', str(mesa_src / 'src'),
    '-isystem', str(mesa_src / 'include'),
    '-isystem', str(mesa_src / 'src/freedreno'),
    '-isystem', str(mesa_src / 'src/freedreno/common'),
    '-isystem', str(mesa_src / 'src/compiler'),
    '-isystem', str(mesa_src / 'src/compiler/nir'),
    '-isystem', str(mesa_src / 'src/compiler/air'),
    '-isystem', str(mesa_src / 'src/gallium/include'),
    '-isystem', str(mesa_build / 'src'),
    '-isystem', str(mesa_build / 'src/compiler'),
    '-isystem', str(mesa_build / 'src/compiler/nir'),
    '-isystem', str(mesa_build / 'src/freedreno'),
    '-isystem', str(mesa_build / 'src/freedreno/common'),
    '-isystem', str(mesa_build / 'src/freedreno/isa'),
]

common = [
    cxx, '-target', 'arm64-apple-ios17.0', '-mcpu=cortex-a73', '-isysroot', sdk,
    '-std=c++17', '-O2', '-g', '-fstack-protector-strong',
    '-DHAKIOS_METAL_A610=1',
    '-DHAKIOS_METAL_NATIVE_ADRENO=1',
    '-DHAKIOS_METAL_MESA=1',
    f'-DHAKIOS_METAL_CACHE_BUILD="{cache_build}"',
    '-I', str(hm / 'include'),
    '-I', str(hm / 'guamp'),
]

core_srcs = [
    'src/pm4.cpp', 'src/gpu.cpp', 'src/command.cpp', 'src/compute.cpp',
    'src/texture.cpp', 'src/render.cpp', 'src/link.cpp', 'src/compiler.cpp',
    'src/metallib.cpp', 'src/c_api.cpp', 'src/fake_gpu.cpp',
]
guamp_srcs = [
    'guamp/native_adreno_transport.cpp',
    'guamp/native_adreno_iokit.cpp',
]

objs = []
obj_dir = out / 'obj'
obj_dir.mkdir(parents=True, exist_ok=True)
for rel in core_srcs + guamp_srcs:
    src = hm / rel
    obj = obj_dir / (rel.replace('/', '_') + '.o')
    extra = ['-Wall', '-Wextra', '-Werror'] if rel.startswith('guamp/') else ['-Wall', '-Wextra', '-Wno-unused-parameter']
    if rel in ('src/compiler.cpp', 'src/texture.cpp'):
        extra += mesa_defs + mesa_inc
    cmd = [*common, *extra, '-c', str(src), '-o', str(obj)]
    r = subprocess.run(cmd, text=True, capture_output=True)
    if r.returncode != 0:
        raise SystemExit(f'Compile failed for {rel}:\n{r.stderr}\n{r.stdout}')
    objs.append(str(obj))

lib = out / 'libhakios-metal.a'
subprocess.run(['xcrun', 'libtool', '-static', '-o', str(lib), *objs], check=True)
print(f'PASS: {lib} ({lib.stat().st_size} bytes, {len(objs)} objects)')
PY
