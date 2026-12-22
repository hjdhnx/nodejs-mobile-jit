#!/bin/bash

set -e

ROOT=${PWD}

SCRIPT_DIR="$(dirname "$BASH_SOURCE")"
cd "$SCRIPT_DIR"
SCRIPT_DIR=${PWD}

#should be the node's source root
cd ../

LIBRARY_PATH='out/Release'
TARGET_LIBRARY_PATH='tools/ios-framework/bin'
NODELIB_PROJECT_PATH='tools/ios-framework'
XCODE_PROJECT_PATH='tools/ios-framework/NodeMobile.xcodeproj/project.pbxproj'

# Flavor switch (mobile-only; see "The lite variant" in docs/BUILDING.md on the
# recipe branch). "full" (default) includes all features; "lite" is the size-reduced
# build. Read here and threaded into both configure blocks and the static-lib
# link list.
FLAVOR="${NODEJS_MOBILE_FLAVOR:-full}"
ICU_PROFILE_GYP_DEFINES=""
if [ "$FLAVOR" != "full" ] && [ "$FLAVOR" != "lite" ]; then
  echo "Error: NODEJS_MOBILE_FLAVOR must be 'full' or 'lite'"; exit 1
fi
echo "iOS build flavor: $FLAVOR"

INTL="full-icu"
# JIT build for DsPlayer (ios-jit branch): keep TurboFan + Maglev + the native
# WebAssembly engine compiled in, and do NOT bake in a default `--jitless`.
# V8 is compiled as a normal JIT build; the app decides at runtime:
#   - JIT permitted (process has CS_DEBUGGED / dynamic-codesigning) -> run as is
#   - not permitted -> launch node with `--jitless` on argv (runtime flag, works
#     because the binary is not built with V8_JITLESS / V8_LITE_MODE)
# The runtime flag path is exactly the old jitless behaviour (polywasm kicks in
# when the engine exposes no WebAssembly global).
V8_LITE_MODE=""
V8_NO_TURBOFAN_GYP_DEFINES=""
V8_DISABLE_MAGLEV=""
LITE_FLAGS="" 
if [ "$FLAVOR" = "lite" ]; then
  ICU_PROFILE_GYP_DEFINES="node_mobile_icu_profile=danmu-lite.json"
  # lite additionally drops features size-constrained consumers don't need.
  # Deliberately no --experimental-enable-pointer-compression, unlike Android
  # lite: V8 reserves the 4GB cage as one mmap of 4GB + (4GB - page) which it
  # then trims to alignment, and an iOS app without the
  # com.apple.developer.kernel.extended-virtual-addressing entitlement gets at
  # most 7.375GB of address space, so that reservation can never succeed and V8
  # aborts the process during Isolate init. See "Pointer compression" in
  # docs/BUILDING.md on the recipe branch.
  LITE_FLAGS="--without-amaro --without-inspector --without-sqlite --disable-single-executable-application --v8-disable-object-print"
fi

declare -a outputs_common=(
  "libabseil.a"
  "libada.a"
  "libbrotli.a"
  "libcares.a"
  "libhistogram.a"
  "libllhttp.a"
  "libmerve.a"
  "libnbytes.a"
  "libncrypto.a"
  # v24.20.0 split EnginePointer out of ncrypto into its own target; libnode_base
  # references it, so the framework link needs the archive too.
  "libncrypto_engine.a"
  "libnghttp2.a"
  "libnode.a"
  # node's own objects; upstream v24.19.0 split them out of libnode into the
  # node_base target, leaving libnode holding only the snapshot stub.
  "libnode_base.a"
  "libopenssl.a"
  "libsimdjson.a"
  "libsimdutf.a"
  "libuv.a"
  "libuvwasi.a"
  "libv8_base_without_compiler.a"
  "libv8_compiler.a"
  "libv8_libbase.a"
  "libv8_libplatform.a"
  "libv8_snapshot.a"
  "libv8_zlib.a"
  "libhighway.a"
  "libzlib.a"
  "libzstd.a"
  # Full ICU is linked in both flavors.
  "libicudata.a"
  "libicui18n.a"
  "libicuucx.a"
)
# Static libs present only in the full flavor. lite's configure flags mean these
# are never built, so for lite they are neither copied nor linked (their
# Frameworks-phase lines are scrubbed from the pbxproj in build_framework_* via
# the existing grep -vF idiom):
#   libcrdtp                 -- --without-inspector
#   libsqlite                -- --without-sqlite
# Full ICU is in outputs_common; only optional feature archives are omitted.
# NB: libv8_snapshot stays in outputs_common — it is the runtime isolate-setup
# lib (setup-isolate-deserialize) linked by BOTH flavors. libv8_init
# (setup-isolate-full) is only a dependency of the host mksnapshot tool and is
# never linked into the framework.
#
# Also built but NEVER copied or linked (the pbxproj -all_load force-links
# every member of every listed archive, so anything listed here ships as dead
# code): libv8_initializers / libv8_initializers_slow hold the mksnapshot-only
# builtin generators — the framework boots by snapshot deserialize;
# libgtest/libgtest_main are test-only.
declare -a outputs_full_only=(
  "libcrdtp.a"
  "libsqlite.a"
)
declare -a outputs_x64_only=()
declare -a outputs_arm64_only=(
  "libzlib_data_chunk_simd.a"
)

if [ "$FLAVOR" = "lite" ]; then
  declare -a outputs_arm64=("${outputs_common[@]}" "${outputs_arm64_only[@]}")
else
  declare -a outputs_arm64=("${outputs_common[@]}" "${outputs_full_only[@]}" "${outputs_arm64_only[@]}")
fi

# --- Chunked build (DsPlayer ios-jit CI) -----------------------------------
# A cold JIT build (TurboFan + Maglev + native wasm) needs far more than one
# 120-minute GitHub Actions job: run 2 of ios-jit.yml was still inside
# v8_base_without_compiler when the job timed out. With DS_BUILD_RESUME set and
# a previously cached out/ present, the script keeps the object files, ages every
# input below them so make treats the restored targets as up to date, and stops
# make after DS_BUILD_BUDGET seconds (exit 75 = partial, cache and continue).

# make's staleness test is "prerequisite NEWER than target", so re-materialized
# sources and configure's regenerated files must not outdate the cached objects.
# Objects and archives keep their real mtimes; everything else is back-dated.
age_inputs_below_cached_objects() {
  find . -path ./out -prune -o -type f -exec touch -t 202001010000 {} +
  find out -type f ! -name '*.o' ! -name '*.a' -exec touch -t 202001010000 {} +
}

# Runs a command under a wall-clock budget. Exit 75 when the budget ran out
# (make was signalled; it deletes the targets whose recipes it interrupted),
# otherwise the command's own status.
ds_timed() {
  local budget="${DS_BUILD_BUDGET:-}"
  [ -n "$budget" ] || { "$@"; return; }
  local marker="${TMPDIR:-/tmp}/ds-build-budget.$$"
  "$@" &
  local pid=$!
  ( sleep "$budget"; touch "$marker"; kill -TERM "$pid" 2>/dev/null ) &
  local alarm=$!
  local rc=0
  wait "$pid" || rc=$?
  kill "$alarm" 2>/dev/null
  wait "$alarm" 2>/dev/null
  if [ -e "$marker" ]; then
    rm -f "$marker"
    echo "DS_BUILD_BUDGET (${budget}s) reached: stopping make, partial objects are kept"
    # make has already waited for its children; this only guards stragglers
    # from writing into an object after the cache snapshot starts.
    local i
    for i in 1 2 3 4 5 6; do
      pgrep -x clang >/dev/null 2>&1 || break
      sleep 10
    done
    return 75
  fi
  return "$rc"
}

build_for_arm64_device() {
  if [ -n "${DS_BUILD_RESUME:-}" ] && [ -d "$LIBRARY_PATH/obj.target" ]; then
    echo "DS_BUILD_RESUME: keeping out/ and continuing the previous partial build"
  else
    make clean
  fi
  GYP_DEFINES="target_arch=arm64 host_os=mac target_os=ios $V8_NO_TURBOFAN_GYP_DEFINES $ICU_PROFILE_GYP_DEFINES"
  export GYP_DEFINES
  ./configure \
    --dest-os=ios \
    --dest-cpu=arm64 \
    --with-intl=$INTL \
    $LITE_FLAGS \
    --cross-compiling \
    --enable-static \
    --openssl-no-asm \
    $V8_LITE_MODE \
    $V8_DISABLE_MAGLEV \
    --without-node-code-cache \
    --without-node-snapshot
  if [ -n "${DS_BUILD_RESUME:-}" ] && [ -d "$LIBRARY_PATH/obj.target" ]; then
    age_inputs_below_cached_objects
  fi
  local rc=0
  ds_timed make -j$(getconf _NPROCESSORS_ONLN) || rc=$?
  if [ "$rc" -eq 75 ]; then
    exit 75
  elif [ "$rc" -ne 0 ]; then
    exit "$rc"
  fi
  # With v8_enable_turbofan=0 nothing depends on the stub v8_compiler target
  # (executables link the mksnapshot source set), but the framework must link
  # the stub for v8_base's unguarded compiler::NewCompilationJob reference.
  # -C out: the alias only exists in the gyp-generated Makefile, not the
  # upstream root one.
  make -C out v8_compiler BUILDTYPE=Release -j$(getconf _NPROCESSORS_ONLN)

  # Move compilation outputs
  mkdir -p $TARGET_LIBRARY_PATH/arm64-device
  for output_file in "${outputs_arm64[@]}"; do
    cp $LIBRARY_PATH/$output_file $TARGET_LIBRARY_PATH/arm64-device/
  done
}

build_for_arm64_simulator() {
  make clean
  GYP_DEFINES="target_arch=arm64 host_os=mac target_os=ios $V8_NO_TURBOFAN_GYP_DEFINES $ICU_PROFILE_GYP_DEFINES"
  export GYP_DEFINES
  ./configure \
    --dest-os=ios \
    --dest-cpu=arm64 \
    --with-intl=$INTL \
    $LITE_FLAGS \
    --cross-compiling \
    --enable-static \
    --openssl-no-asm \
    $V8_LITE_MODE \
    $V8_DISABLE_MAGLEV \
    --without-node-code-cache \
    --without-node-snapshot \
    --ios-simulator
  make -j$(getconf _NPROCESSORS_ONLN)
  # Same stub-target build as the device path (see comment there).
  make -C out v8_compiler BUILDTYPE=Release -j$(getconf _NPROCESSORS_ONLN)

  # Move compilation outputs
  mkdir -p $TARGET_LIBRARY_PATH/arm64-simulator
  for output_file in "${outputs_arm64[@]}"; do
      cp $LIBRARY_PATH/$output_file $TARGET_LIBRARY_PATH/arm64-simulator/
  done
}

build_framework_for_arm64_device() {
  # Move libraries to the correct location
  for output_file in "${outputs_arm64[@]}"; do
    rm -f $TARGET_LIBRARY_PATH/$output_file
    mv $TARGET_LIBRARY_PATH/arm64-device/$output_file $TARGET_LIBRARY_PATH/$output_file
  done
  # Remove libraries that do not exist for this target
  cp $XCODE_PROJECT_PATH $XCODE_PROJECT_PATH.bak
  for output_file in "${outputs_x64_only[@]}"; do
    grep -vF "$output_file" $XCODE_PROJECT_PATH > temp && mv temp $XCODE_PROJECT_PATH
  done
  # Lite flavor: inspector/sqlite are --without'd, so their static libs are not
  # built — strip their Frameworks-phase lines so the link doesn't fail.
  if [ "$FLAVOR" = "lite" ]; then
    for output_file in "${outputs_full_only[@]}"; do
      grep -vF "$output_file" $XCODE_PROJECT_PATH > temp && mv temp $XCODE_PROJECT_PATH
    done
  fi
  # Compile the Framework Xcode project for arm64 device
  xcodebuild build \
    -project $NODELIB_PROJECT_PATH/NodeMobile.xcodeproj \
    -target "NodeMobile" \
    -configuration Release \
    -arch arm64 \
    -sdk "iphoneos" \
    SYMROOT=$FRAMEWORK_TARGET_DIR/iphoneos-arm64
  mv $XCODE_PROJECT_PATH.bak $XCODE_PROJECT_PATH
}

build_framework_for_arm64_simulator() {
  # Move libraries to the correct location
  for output_file in "${outputs_arm64[@]}"; do
    rm -f $TARGET_LIBRARY_PATH/$output_file
    mv $TARGET_LIBRARY_PATH/arm64-simulator/$output_file $TARGET_LIBRARY_PATH/$output_file
  done
  # Remove libraries that do not exist for this target
  cp $XCODE_PROJECT_PATH $XCODE_PROJECT_PATH.bak
  for output_file in "${outputs_x64_only[@]}"; do
    grep -vF "$output_file" $XCODE_PROJECT_PATH > temp && mv temp $XCODE_PROJECT_PATH
  done
  # Lite flavor: inspector/sqlite are --without'd, so their static libs are not
  # built — strip their Frameworks-phase lines so the link doesn't fail.
  if [ "$FLAVOR" = "lite" ]; then
    for output_file in "${outputs_full_only[@]}"; do
      grep -vF "$output_file" $XCODE_PROJECT_PATH > temp && mv temp $XCODE_PROJECT_PATH
    done
  fi
  # Compile the Framework Xcode project for arm64 simulator
  xcodebuild build \
    -project $NODELIB_PROJECT_PATH/NodeMobile.xcodeproj \
    -target "NodeMobile" \
    -configuration Release \
    -arch arm64 \
    -sdk "iphonesimulator" \
    SYMROOT=$FRAMEWORK_TARGET_DIR/iphonesimulator-arm64
  mv $XCODE_PROJECT_PATH.bak $XCODE_PROJECT_PATH
}

combine_frameworks() {
  # x86_64 (Intel Mac) simulator support was dropped for v24: Intel Macs are
  # EOL and Apple Silicon runs the arm64 simulator natively. The xcframework
  # ships an arm64 device slice and an arm64 simulator slice.
  XCFRAMEWORK=$FRAMEWORK_TARGET_DIR/NodeMobile.xcframework
  xcodebuild -create-xcframework \
    -framework $FRAMEWORK_TARGET_DIR/iphoneos-arm64/Release-iphoneos/NodeMobile.framework \
    -framework $FRAMEWORK_TARGET_DIR/iphonesimulator-arm64/Release-iphonesimulator/NodeMobile.framework \
    -output $XCFRAMEWORK

  echo "Framework built: $XCFRAMEWORK"
}

# Create a path to build the framework into
set_framework_target_dir() {
  if [ -z "$1" ]; then
    mkdir -p out_ios
    cd out_ios
    FRAMEWORK_TARGET_DIR=${PWD}
    cd ../
  else
    rm -rf out_ios_$1
    mkdir -p out_ios_$1
    cd out_ios_$1
    FRAMEWORK_TARGET_DIR=${PWD}
    cd ../
  fi
}

# Interpret the command line arguments
if [[ $1 == "arm64" ]]; then
  set_framework_target_dir $1
  build_for_arm64_device
  build_framework_for_arm64_device
elif [[ $1 == "arm64-simulator" ]]; then
  set_framework_target_dir $1
  build_for_arm64_simulator
  build_framework_for_arm64_simulator
elif [[ $1 == "combine_frameworks" ]]; then
  set_framework_target_dir
  combine_frameworks
elif [[ $1 == "--help" ]]; then
  echo "Usage: ios_framework_prepare.sh arm64|arm64-simulator|combine_frameworks"
  exit 1
else
  build_for_arm64_device
  build_for_arm64_simulator

  set_framework_target_dir "arm64"
  build_framework_for_arm64_device
  set_framework_target_dir "arm64-simulator"
  build_framework_for_arm64_simulator
  set_framework_target_dir
  combine_frameworks

  source $SCRIPT_DIR/copy_libnode_headers.sh ios
fi

cd "$ROOT"
