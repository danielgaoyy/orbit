#!/usr/bin/env bash
set -euo pipefail

# Resolve relative CARGO_TARGET_DIR against the caller's working directory before `cd`.
if [[ -n "${CARGO_TARGET_DIR:-}" && "${CARGO_TARGET_DIR}" != /* ]]; then
  export CARGO_TARGET_DIR="$PWD/${CARGO_TARGET_DIR}"
fi

# Generate Swift (`OrbitAppleKit/Sources/{OrbitCoreFFI,orbit_ffi_uniffiFFI/include}`) and Android Kotlin
# bindings from the same UniFFI crate (`--features desktop-ffi` for Apple, default features for Android).
cd "$(dirname "${BASH_SOURCE[0]}")/.."
swift_src_dir=apps/apple/Packages/OrbitAppleKit/Sources/OrbitCoreFFI
swift_c_dir=apps/apple/Packages/OrbitAppleKit/Sources/orbit_ffi_uniffiFFI/include
kotlin_dir=apps/android/app/src/main/java

check_mode=0
if [[ $# == 1 && $1 == --check ]]; then
  check_mode=1
elif [[ $# != 0 ]]; then
  echo "Usage: $0 [--check]" >&2
  exit 2
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
gen_swift="$tmp/swift"
gen_kotlin="$tmp/kotlin"
mkdir -p "$gen_swift" "$gen_kotlin"

ext=so
if [[ $(uname -s) == Darwin ]]; then
  ext=dylib
fi
target_dir="${CARGO_TARGET_DIR:-target}"
library="$target_dir/debug/liborbit_ffi_uniffi.$ext"
bindgen_bin="$target_dir/debug/uniffi-bindgen"

cargo build -p orbit-uniffi-bindgen --bin uniffi-bindgen

# Build Android (default features) first, then Apple/Desktop (`--features desktop-ffi`) last so
# `target/debug` remains aligned with the workspace's `--features orbit-ffi-uniffi/desktop-ffi` cache.
cargo build -p orbit-ffi-uniffi
"$bindgen_bin" generate \
  --library "$library" --config apps/android/uniffi.toml --language kotlin --no-format --out-dir "$gen_kotlin"

cargo build -p orbit-ffi-uniffi --features desktop-ffi
"$bindgen_bin" generate \
  --library "$library" --language swift --out-dir "$gen_swift"

if [[ $check_mode == 1 ]]; then
  node - "$swift_src_dir" "$swift_c_dir" "$gen_swift" "$kotlin_dir/uniffi" "$gen_kotlin/uniffi" <<'NODE'
const fs = require('node:fs');
const path = require('node:path');

const [swiftSrcDir, swiftCDir, genSwiftDir, kotlinDir, genKotlinDir] = process.argv.slice(2);

let status = 0;

function compareFile(checkedInPath, generatedPath) {
  if (!fs.existsSync(checkedInPath)) {
    console.error(`Missing checked-in file: ${checkedInPath}`);
    status = 1;
    return;
  }
  if (!fs.existsSync(generatedPath)) {
    console.error(`Missing generated file: ${generatedPath}`);
    status = 1;
    return;
  }
  const expBuf = fs.readFileSync(checkedInPath);
  const actBuf = fs.readFileSync(generatedPath);
  if (Buffer.compare(expBuf, actBuf) !== 0) {
    console.error(`Files differ: ${checkedInPath} vs ${generatedPath}`);
    status = 1;
  }
}

function listFiles(root) {
  const out = new Map();
  if (!fs.existsSync(root)) return out;
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      const rel = path.relative(root, full);
      if (entry.isDirectory()) {
        walk(full);
      } else if (entry.isFile()) {
        out.set(rel, full);
      }
    }
  };
  walk(root);
  return out;
}

// Strict bidirectional comparison on Swift + C header artifacts so stale files or newly emitted
// UniFFI outputs never slip past `--check`.
const expectedSwiftMap = new Map([
  ['orbit_ffi_uniffi.swift', path.join(swiftSrcDir, 'orbit_ffi_uniffi.swift')],
  ['orbit_ffi_uniffiFFI.h', path.join(swiftCDir, 'orbit_ffi_uniffiFFI.h')],
  ['orbit_ffi_uniffiFFI.modulemap', path.join(swiftCDir, 'module.modulemap')],
]);
const actualSwiftGen = listFiles(genSwiftDir);
for (const [genName, checkedInPath] of expectedSwiftMap.entries()) {
  const genPath = actualSwiftGen.get(genName);
  if (!genPath) {
    console.error(`Missing generated Swift artifact (${genSwiftDir}): ${genName}`);
    status = 1;
  } else {
    compareFile(checkedInPath, genPath);
  }
}
for (const genName of actualSwiftGen.keys()) {
  if (!expectedSwiftMap.has(genName)) {
    console.error(`Unexpected generated Swift artifact (${genSwiftDir}): ${genName}`);
    status = 1;
  }
}
for (const rel of listFiles(swiftSrcDir).keys()) {
  if (rel !== 'orbit_ffi_uniffi.swift') {
    console.error(`Unexpected checked-in file in ${swiftSrcDir}: ${rel}`);
    status = 1;
  }
}
for (const rel of listFiles(swiftCDir).keys()) {
  if (rel !== 'orbit_ffi_uniffiFFI.h' && rel !== 'module.modulemap') {
    console.error(`Unexpected checked-in file in ${swiftCDir}: ${rel}`);
    status = 1;
  }
}

const expectedKotlin = listFiles(kotlinDir);
const actualKotlin = listFiles(genKotlinDir);
for (const rel of new Set([...expectedKotlin.keys(), ...actualKotlin.keys()])) {
  const expPath = expectedKotlin.get(rel);
  const actPath = actualKotlin.get(rel);
  if (!expPath) {
    console.error(`Only in generated (${genKotlinDir}): ${rel}`);
    status = 1;
  } else if (!actPath) {
    console.error(`Only in checked-in (${kotlinDir}): ${rel}`);
    status = 1;
  } else {
    compareFile(expPath, actPath);
  }
}

process.exit(status);
NODE
  exit 0
fi

mkdir -p "$swift_src_dir" "$swift_c_dir" "$kotlin_dir/uniffi"
cp "$gen_swift/orbit_ffi_uniffi.swift" "$swift_src_dir/orbit_ffi_uniffi.swift"
cp "$gen_swift/orbit_ffi_uniffiFFI.h" "$swift_c_dir/orbit_ffi_uniffiFFI.h"
cp "$gen_swift/orbit_ffi_uniffiFFI.modulemap" "$swift_c_dir/module.modulemap"
rm -rf "$kotlin_dir/uniffi"
cp -R "$gen_kotlin/uniffi" "$kotlin_dir/uniffi"

echo "Synchronized Swift ($swift_src_dir + $swift_c_dir) and Kotlin ($kotlin_dir/uniffi/orbit_ffi_uniffi) bindings."
