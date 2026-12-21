#!/usr/bin/env bash
# Builds the code-mode VM: QuickJS-ng plus codemode_glue.c, compiled to a WASI reactor module.
#
# Requirements (macOS): brew install llvm lld wasi-libc wasi-runtimes
# Usage: Engines/CodeModeQuickJS/build.sh
set -euo pipefail

QUICKJS_TAG="v0.18.0"
QUICKJS_COMMIT="d7215b0ad3fc2c562e8317fd9bca058fd4863804"

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
out_dir="$root/Sources/SwiftAgentHarness/Core/ToolSystem/CodeMode/Engine"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

clang="${CLANG:-$(brew --prefix llvm)/bin/clang}"
sysroot="${WASI_SYSROOT:-$(brew --prefix)/share/wasi-sysroot}"

git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$QUICKJS_TAG" https://github.com/quickjs-ng/quickjs.git "$work/quickjs"
actual="$(git -C "$work/quickjs" rev-parse HEAD)"
if [[ "$actual" != "$QUICKJS_COMMIT" ]]; then
    echo "QuickJS-ng $QUICKJS_TAG resolved to $actual, expected $QUICKJS_COMMIT" >&2
    exit 1
fi

python3 - "$here/prelude.js" "$work/prelude.h" <<'EOF'
import sys
data = open(sys.argv[1], 'rb').read()
body = ',\n'.join(', '.join(f'0x{b:02x}' for b in data[i:i + 16]) for i in range(0, len(data), 16))
open(sys.argv[2], 'w').write(
    f'static const unsigned char codemode_prelude_js[] = {{\n{body}\n}};\n'
    f'static const unsigned int codemode_prelude_js_len = {len(data)};\n'
)
EOF

exports=(cm_init cm_run cm_deliver cm_take cm_alloc cm_free)
export_flags=()
for name in "${exports[@]}"; do export_flags+=("-Wl,--export=$name"); done

"$clang" --target=wasm32-wasip1 --sysroot="$sysroot" -O2 -std=gnu11 \
    -D_GNU_SOURCE -D_WASI_EMULATED_PROCESS_CLOCKS -D_WASI_EMULATED_SIGNAL \
    -Wno-everything \
    -I"$work/quickjs" -I"$work" \
    -mexec-model=reactor \
    -Wl,-z,stack-size=2097152 -Wl,--max-memory=268435456 -Wl,--strip-all \
    "${export_flags[@]}" \
    -o "$work/quickjs-codemode.wasm" \
    "$here/codemode_glue.c" \
    "$work/quickjs/quickjs.c" "$work/quickjs/libregexp.c" "$work/quickjs/libunicode.c" "$work/quickjs/dtoa.c" \
    -lwasi-emulated-process-clocks -lwasi-emulated-signal

mkdir -p "$out_dir"
cp "$work/quickjs-codemode.wasm" "$out_dir/quickjs-codemode.wasm"
shasum -a 256 "$out_dir/quickjs-codemode.wasm" | awk '{print $1}'
