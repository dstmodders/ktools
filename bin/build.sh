#!/usr/bin/env bash
#
# Build standalone ktech and krane binaries for Linux, macOS, and Windows.
#
# Linux and Windows targets build inside Debian Docker containers. macOS targets
# build natively and must match the host architecture.
#
# Usage:
#   build.sh [flags]
#
# Examples:
#   build.sh
#   build.sh --target linux-amd64
#   build.sh -t linux-amd64,windows-amd64 -j 2
#   build.sh --clean --target linux-amd64
#   build.sh --force --target linux-amd64
#   build.sh --smoke --target linux-amd64
#
# Flags:
#   -j, --jobs <number>        Number of parallel build jobs
#                              (default: automatic)
#
#   -o, --output <directory>   Output directory for completed binaries
#                              (default: "releases")
#
#   -s, --smoke                Run post-build smoke tests on linux/macOS targets
#                              (PNG/TEX/zip roundtrip)
#
#   -t, --target <target>      Build target; repeatable or comma-separated:
#                              linux-amd64, linux-arm64, macos-x86_64,
#                              macos-arm64, macos-native, windows-amd64,
#                              windows-arm64, all
#                              (default: native macOS target on macOS, all
#                              Linux/Windows targets on Linux)
#
#   -c, --clean                Remove selected dependency caches before building
#   -f, --force                Replace existing binaries after checks
#   -h, --help                 Show this help message
#
# Environment Variables:
#   IMAGEMAGICK_VERSION        ImageMagick tag
#                              (default "7.1.1-6")
#
#   NO_COLOR                   Set to 1 to disable terminal colors
#                              (see no-color.org, default "0")
#
set -euo pipefail

# define constants
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${BASE_DIR}/.." && pwd -P)"
ZLIB_VERSION='1.3.1'
LIBPNG_VERSION='1.6.47'
JPEG_VERSION='9f'
LIBZIP_VERSION='1.11.4'
CONTAINER_IMAGE='debian:bookworm'
MINGW_HOST='x86_64-w64-mingw32'
MINGW_ARM64_HOST='aarch64-w64-mingw32'
LLVM_MINGW_VERSION='20260826'
LLVM_MINGW_SHA256='cee8d2ce3da5145ce4dc882e70d0b0719a783d53a99752c60948fc0659975a65'
LLVM_MINGW_ARCHIVE="llvm-mingw-${LLVM_MINGW_VERSION}-ucrt-ubuntu-22.04-x86_64.tar.xz"

readonly BASE_DIR ROOT_DIR
readonly CONTAINER_IMAGE MINGW_HOST MINGW_ARM64_HOST LLVM_MINGW_VERSION
readonly LLVM_MINGW_SHA256 LLVM_MINGW_ARCHIVE
readonly ZLIB_VERSION LIBPNG_VERSION JPEG_VERSION LIBZIP_VERSION

# shellcheck disable=SC1091
source "${BASE_DIR}/common.sh"

# define defaults for environment variables
IMAGEMAGICK_VERSION="${IMAGEMAGICK_VERSION:-7.1.1-6}"
NO_COLOR="${NO_COLOR:-0}"
CACHE_SIGNATURE="ktools-standalone-v2|${IMAGEMAGICK_VERSION}|${ZLIB_VERSION}|${LIBPNG_VERSION}|${JPEG_VERSION}|${LIBZIP_VERSION}"
readonly CACHE_SIGNATURE

# define flags
FLAG_JOBS=''
FLAG_OUTPUT='releases'
FLAG_TARGETS=''
FLAG_CLEAN='0'
FLAG_FORCE='0'
FLAG_SMOKE='0'

# define build state
HOST_SYSTEM="$(uname -s)"
HOST_ARCH=''
OUTPUT_DIR=''
WORK_DIR=''
CACHE_DIR=''
STAGE_DIR=''
target=''
STAGING_DIRS=()
TARGETS=()
DEFAULT_TARGETS=()

case "$(uname -m)" in
  x86_64 | amd64) HOST_ARCH='x86_64' ;;
  arm64 | aarch64) HOST_ARCH='arm64' ;;
esac

set_flag_jobs() {
  local value="$1"
  if [ -n "${value}" ] && [[ "${value}" =~ ^[0-9]+$ ]] && [ "${value}" -gt 0 ]; then
    FLAG_JOBS="${value}"
  else
    die "flag '--jobs' value should be a positive number"
  fi
}

set_flag_output() {
  local value="$1"
  if [ -n "${value}" ]; then
    FLAG_OUTPUT="${value}"
  else
    die "flag '--output' value should be a directory"
  fi
}

add_flag_target() {
  local value="$1"
  if [ -n "${value}" ]; then
    FLAG_TARGETS="${FLAG_TARGETS:+${FLAG_TARGETS},}${value}"
  else
    die "flag '--target' value should not be empty"
  fi
}

set_default_targets() {
  DEFAULT_TARGETS=(linux-amd64 linux-arm64 windows-amd64 windows-arm64)
  if [ "${HOST_SYSTEM}" = 'Darwin' ]; then
    [ -n "${HOST_ARCH}" ] || die 'unsupported macOS architecture'
    DEFAULT_TARGETS+=("macos-${HOST_ARCH}")
  fi
}

resolve_targets() {
  local -a requested=()
  local requested_target

  TARGETS=()
  if [ -z "${FLAG_TARGETS}" ]; then
    if [ "${HOST_SYSTEM}" = 'Darwin' ]; then
      [ -n "${HOST_ARCH}" ] || die 'unsupported macOS architecture'
      TARGETS=("macos-${HOST_ARCH}")
      return
    fi
    set_default_targets
    TARGETS=("${DEFAULT_TARGETS[@]}")
    return
  fi

  IFS=',' read -r -a requested <<< "${FLAG_TARGETS}"
  if [ "${#requested[@]}" -eq 1 ] && [ "${requested[0]}" = 'all' ]; then
    set_default_targets
    TARGETS=("${DEFAULT_TARGETS[@]}")
    return
  fi

  for requested_target in "${requested[@]}"; do
    if [ "${requested_target}" = 'macos-native' ]; then
      if [ "${HOST_SYSTEM}" != 'Darwin' ] || [ -z "${HOST_ARCH}" ]; then
        die 'macos-native requires a supported macOS host'
      fi
      requested_target="macos-${HOST_ARCH}"
    fi
    case "${requested_target}" in
      linux-amd64 | linux-arm64 | macos-x86_64 | macos-arm64 | windows-amd64 | windows-arm64) ;;
      *) die "unsupported target '${requested_target}'" ;;
    esac
    if [[ " ${TARGETS[*]-} " != *" ${requested_target} "* ]]; then
      TARGETS+=("${requested_target}")
    fi
  done
}

get_target_extension() {
  if [[ "$1" == windows-* ]]; then
    printf '.exe\n'
  else
    printf '\n'
  fi
}

build_target_signature() {
  local value="${CACHE_SIGNATURE}|$1"
  if [ "$1" = 'windows-arm64' ]; then
    value+="|llvm-mingw-${LLVM_MINGW_VERSION}-sha256-${LLVM_MINGW_SHA256}"
  fi
  printf '%s\n' "${value}"
}

get_cross_tool_name() {
  local host="$1"
  local tool="$2"
  if [ "${target}" = 'windows-arm64' ]; then
    case "${tool}" in
      cc) printf '%s-clang\n' "${host}" ;;
      cxx) printf '%s-clang++\n' "${host}" ;;
      *) printf '%s-%s\n' "${host}" "${tool}" ;;
    esac
  else
    case "${tool}" in
      cc) printf '%s-gcc\n' "${host}" ;;
      cxx) printf '%s-g++\n' "${host}" ;;
      *) printf '%s-%s\n' "${host}" "${tool}" ;;
    esac
  fi
}

resolve_absolute_output_dir() {
  local path="$1"
  case "${path}" in
    /*) ;;
    *) path="${ROOT_DIR}/${path}" ;;
  esac
  mkdir -p "${path}"
  cd "${path}" && pwd -P
}

get_target_cache_dir() {
  case "$1" in
    macos-*) printf '%s/deps/ktools-single-build-macos-v2/%s\n' "${ROOT_DIR}" "$1" ;;
    *) printf '%s/deps/ktools-single-build-v2/%s\n' "${ROOT_DIR}" "$1" ;;
  esac
}

recognize_cache_manifest() {
  local manifest_value="$1"
  local target_name="$2"
  local version_index
  local -a fields=()

  IFS='|' read -r -a fields <<< "${manifest_value}"
  case "${fields[0]:-}" in
    ktools-standalone-v1 | ktools-standalone-v2) ;;
    *) return 1 ;;
  esac

  for version_index in 1 2 3 4 5; do
    [ -n "${fields[$version_index]:-}" ] || return 1
  done
  [ "${fields[6]:-}" = "${target_name}" ] || return 1

  if [ "${target_name}" = 'windows-arm64' ]; then
    [ "${#fields[@]}" -eq 8 ] \
      && [[ "${fields[7]}" =~ ^llvm-mingw-[0-9]+-sha256-[[:xdigit:]]{64}$ ]]
  else
    [ "${#fields[@]}" -eq 7 ]
  fi
}

validate_clean_cache() {
  local cache_dir="$1"
  local target_name="$2"
  local cache_root=''
  local manifest="${cache_dir}/.ktools-standalone-cache"
  local existing=''

  cache_root="$(dirname "${cache_dir}")"

  [ ! -L "${ROOT_DIR}/deps" ] || die "refusing to clean cache through symlink '${ROOT_DIR}/deps'"
  [ ! -L "${cache_root}" ] || die "refusing to clean symlinked cache root '${cache_root}'"
  if [ -e "${ROOT_DIR}/deps" ] && [ ! -d "${ROOT_DIR}/deps" ]; then
    die "refusing to clean cache because '${ROOT_DIR}/deps' is not a directory"
  fi
  if [ -e "${cache_root}" ] && [ ! -d "${cache_root}" ]; then
    die "refusing to clean cache because '${cache_root}' is not a directory"
  fi
  [ ! -L "${cache_dir}" ] || die "refusing to clean symlinked build cache '${cache_dir}'"

  if [ -e "${cache_dir}" ]; then
    [ -d "${cache_dir}" ] || die "refusing to clean non-directory build cache '${cache_dir}'"
    [ ! -L "${manifest}" ] && [ -f "${manifest}" ] \
      || die "refusing to clean unowned build cache '${cache_dir}'"
    IFS= read -r existing < "${manifest}" || true
    recognize_cache_manifest "${existing}" "${target_name}" \
      || die "refusing to clean build cache with an unrecognized owner '${cache_dir}'"
  fi
}

is_path_within() {
  local path="${1%/}"
  local parent="${2%/}"

  case "${path}/" in
    "${parent}/"*) return 0 ;;
    *) return 1 ;;
  esac
}

assert_output_paths() {
  local target_name=''
  local cache_target=''
  local output_target_dir=''
  local canonical_output_target=''
  local cache_dir=''
  local extension=''
  local binary=''
  local output_file=''

  for target_name in "${TARGETS[@]}"; do
    output_target_dir="${OUTPUT_DIR}/${target_name}"
    if [ -L "${output_target_dir}" ] && [ ! -d "${output_target_dir}" ]; then
      die "refusing to use non-directory output path '${output_target_dir}'"
    fi
    if [ -e "${output_target_dir}" ] && [ ! -d "${output_target_dir}" ]; then
      die "refusing to use non-directory output path '${output_target_dir}'"
    fi
    if [ -d "${output_target_dir}" ]; then
      canonical_output_target="$(cd "${output_target_dir}" && pwd -P)"
    else
      canonical_output_target="${output_target_dir}"
    fi

    if [ "${FLAG_CLEAN}" = '1' ]; then
      for cache_target in "${TARGETS[@]}"; do
        cache_dir="$(get_target_cache_dir "${cache_target}")"
        if is_path_within "${canonical_output_target}" "${cache_dir}"; then
          die "refusing to remove build cache containing output path '${canonical_output_target}'"
        fi
      done
    fi

    extension="$(get_target_extension "${target_name}")"
    for binary in "ktech${extension}" "krane${extension}"; do
      output_file="${output_target_dir}/${binary}"
      if [ -e "${output_file}" ] || [ -L "${output_file}" ]; then
        [ -f "${output_file}" ] && [ ! -L "${output_file}" ] \
          || die "refusing to replace non-regular output '${output_file}'"
        [ "${FLAG_FORCE}" = '1' ] \
          || die "refusing to replace existing output '${output_file}'"
      fi
    done
  done
}

clean_target_caches() {
  local target_name=''
  local cache_dir=''

  for target_name in "${TARGETS[@]}"; do
    cache_dir="$(get_target_cache_dir "${target_name}")"
    if [ -d "${cache_dir}" ]; then
      rm -rf -- "${cache_dir}"
    fi
  done
}

ensure_cache_manifest() {
  local cache_dir="$1"
  local manifest="${cache_dir}/.ktools-standalone-cache"
  local expected=''
  local existing=''

  expected="$(build_target_signature "$2")"

  if [ -e "${cache_dir}" ]; then
    [ -f "${manifest}" ] || die "refusing to use unowned build cache '${cache_dir}'"
    IFS= read -r existing < "${manifest}" || true
    [ "${existing}" = "${expected}" ] \
      || die "cache versions do not match; use a different deps cache for $2"
    return 0
  fi

  mkdir -p "$(dirname "${cache_dir}")"
  mkdir "${cache_dir}"
  printf '%s\n' "${expected}" > "${manifest}"
}

fetch() {
  local url="$1"
  local dest="$2"
  local temporary=''

  if [ -f "${dest}" ]; then
    print_step_dotted 'Downloading' "$(basename "${dest}")"
    print_step_skipped 'Already downloaded'
    return 0
  fi

  print_step_dotted 'Downloading' "$(basename "${dest}")"
  temporary="$(mktemp "${dest}.partial.XXXXXXXX")"
  if ! curl -fsSL --retry 3 -o "${temporary}" "${url}"; then
    rm -f -- "${temporary}"
    die "download failed for '${url}'"
  fi
  if ln "${temporary}" "${dest}"; then
    rm -f -- "${temporary}"
  elif [ -f "${dest}" ]; then
    rm -f -- "${temporary}"
  else
    rm -f -- "${temporary}"
    die "could not cache download '${dest}'"
  fi
  print_step_success
}

print_separator_if_build_output() {
  if [ "${BUILD_OUTPUT_PENDING:-0}" = '1' ]; then
    print_separator
    BUILD_OUTPUT_PENDING=0
  fi
}

prepare_llvm_mingw() {
  local work_dir="$1"
  local toolchain_root="${CACHE_DIR}/toolchains"
  local toolchain_dir="${toolchain_root}/llvm-mingw-${LLVM_MINGW_VERSION}-ucrt"
  local marker="${toolchain_dir}/.ktools-llvm-mingw"
  local archive="${CACHE_DIR}/downloads/${LLVM_MINGW_ARCHIVE}"
  local expected="${LLVM_MINGW_VERSION}|${LLVM_MINGW_SHA256}"
  local existing=''
  local executable=''

  if [ -e "${toolchain_dir}" ]; then
    [ -f "${marker}" ] || die "refusing to use incomplete LLVM-MinGW toolchain '${toolchain_dir}'"
    IFS= read -r existing < "${marker}" || true
    [ "${existing}" = "${expected}" ] || die 'cached LLVM-MinGW toolchain signature does not match'
    print_step_dotted 'Preparing LLVM-MinGW' "${LLVM_MINGW_VERSION}"
    print_step_skipped 'Already installed'
  else
    mkdir -p "${CACHE_DIR}/downloads" "${toolchain_root}"
    fetch \
      "https://github.com/mstorsjo/llvm-mingw/releases/download/${LLVM_MINGW_VERSION}/${LLVM_MINGW_ARCHIVE}" \
      "${archive}"
    printf '%s  %s\n' "${LLVM_MINGW_SHA256}" "${archive}" | sha256sum -c --status - \
      || die 'LLVM-MinGW archive checksum mismatch'
    mkdir -p "${work_dir}/llvm-mingw"
    tar -xJf "${archive}" -C "${work_dir}/llvm-mingw" --strip-components=1
    printf '%s\n' "${expected}" > "${work_dir}/llvm-mingw/.ktools-llvm-mingw"
    mv "${work_dir}/llvm-mingw" "${toolchain_dir}" \
      || die "could not install LLVM-MinGW toolchain '${toolchain_dir}'"
    print_step_dotted 'Preparing LLVM-MinGW' "${LLVM_MINGW_VERSION}"
    print_step_success
  fi

  for executable in clang clang++ ar ranlib windres strip objdump; do
    [ -x "${toolchain_dir}/bin/${MINGW_ARM64_HOST}-${executable}" ] \
      || die "LLVM-MinGW is missing ${MINGW_ARM64_HOST}-${executable}"
  done
  PATH="${toolchain_dir}/bin:${PATH}"
  export PATH
}

build_libzip() {
  local work_dir="$1"
  local prefix="$2"
  local host="$3"
  local source_dir="${work_dir}/src/libzip-${LIBZIP_VERSION}"
  local build_dir="${work_dir}/libzip-build"
  local processor='AMD64'
  local -a args=(
    -S "${source_dir}"
    -B "${build_dir}"
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_INSTALL_PREFIX="${prefix}"
    -DCMAKE_INSTALL_LIBDIR=lib
    -DBUILD_SHARED_LIBS=OFF
    -DENABLE_BZIP2=OFF
    -DENABLE_LZMA=OFF
    -DENABLE_ZSTD=OFF
    -DENABLE_OPENSSL=OFF
    -DENABLE_COMMONCRYPTO=OFF
    -DENABLE_GNUTLS=OFF
    -DENABLE_MBEDTLS=OFF
    -DCMAKE_PREFIX_PATH="${prefix}"
    -DZLIB_INCLUDE_DIR="${prefix}/include"
    -DZLIB_LIBRARY="${prefix}/lib/libz.a"
  )

  if [ -f "${prefix}/.ktools-libzip-complete" ]; then
    print_separator_if_build_output
    print_step_dotted 'Building libzip' "${target}"
    print_step_skipped 'Already built'
    return 0
  fi
  tar -xJf "${CACHE_DIR}/downloads/libzip-${LIBZIP_VERSION}.tar.xz" -C "${work_dir}/src"
  if [ -n "${host}" ]; then
    if [ "${target}" = 'windows-arm64' ]; then
      processor='ARM64'
    fi
    args+=(
      -DCMAKE_SYSTEM_NAME=Windows
      "-DCMAKE_SYSTEM_PROCESSOR=${processor}"
      "-DCMAKE_C_COMPILER=$(command -v "$(get_cross_tool_name "${host}" cc)")"
      "-DCMAKE_CXX_COMPILER=$(command -v "$(get_cross_tool_name "${host}" cxx)")"
      "-DCMAKE_RC_COMPILER=$(command -v "$(get_cross_tool_name "${host}" windres)")"
      "-DCMAKE_AR=$(command -v "$(get_cross_tool_name "${host}" ar)")"
      "-DCMAKE_RANLIB=$(command -v "$(get_cross_tool_name "${host}" ranlib)")"
      "-DCMAKE_FIND_ROOT_PATH=${prefix}"
      -DCMAKE_FIND_ROOT_PATH_MODE_PROGRAM=NEVER
      -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY
      -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY
      -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=ONLY
    )
  elif [[ "${target}" == macos-* ]]; then
    args+=("-DCMAKE_OSX_ARCHITECTURES=${target#macos-}")
    if [ "${target#macos-}" = 'arm64' ]; then
      args+=(-DCMAKE_OSX_DEPLOYMENT_TARGET=11.0)
    else
      args+=(-DCMAKE_OSX_DEPLOYMENT_TARGET=10.15)
    fi
  fi

  print_separator_if_build_output
  print_step 'Building libzip' "${target}"
  printf '\n'
  print_separator
  CMAKE_POLICY_VERSION_MINIMUM=3.5 cmake "${args[@]}"
  cmake --build "${build_dir}" --parallel "${FLAG_JOBS}"
  cmake --install "${build_dir}"
  touch "${prefix}/.ktools-libzip-complete"
  BUILD_OUTPUT_PENDING=1
}

run_with_compiler() {
  local host="$1"
  shift
  if [ -z "${host}" ]; then
    "$@"
    return 0
  fi
  CC="$(get_cross_tool_name "${host}" cc)" \
  CXX="$(get_cross_tool_name "${host}" cxx)" \
  AR="$(get_cross_tool_name "${host}" ar)" \
  RANLIB="$(get_cross_tool_name "${host}" ranlib)" \
    "$@"
}

build_dependencies() {
  local work_dir="$1"
  local prefix="$2"
  local host="$3"
  local source_dir="${work_dir}/src"
  local -a host_args=()
  local help=''
  local -a flags=()

  BUILD_OUTPUT_PENDING=0
  mkdir -p "${source_dir}" "${CACHE_DIR}/downloads" "${prefix}"
  if [ -n "${host}" ]; then
    host_args=(--host="${host}")
  fi

  fetch \
    "https://github.com/madler/zlib/releases/download/v${ZLIB_VERSION}/zlib-${ZLIB_VERSION}.tar.gz" \
    "${CACHE_DIR}/downloads/zlib-${ZLIB_VERSION}.tar.gz"
  fetch \
    "https://www.ijg.org/files/jpegsrc.v${JPEG_VERSION}.tar.gz" \
    "${CACHE_DIR}/downloads/jpegsrc.v${JPEG_VERSION}.tar.gz"
  fetch \
    "https://github.com/pnggroup/libpng/archive/refs/tags/v${LIBPNG_VERSION}.tar.gz" \
    "${CACHE_DIR}/downloads/libpng-${LIBPNG_VERSION}.tar.gz"
  fetch \
    "https://libzip.org/download/libzip-${LIBZIP_VERSION}.tar.xz" \
    "${CACHE_DIR}/downloads/libzip-${LIBZIP_VERSION}.tar.xz"

  if [ -f "${prefix}/.ktools-zlib-complete" ]; then
    print_separator_if_build_output
    print_step_dotted 'Building zlib' "${target}"
    print_step_skipped 'Already built'
  else
    print_separator_if_build_output
    print_step 'Building zlib' "${target}"
    printf '\n'
    print_separator
    tar -xzf "${CACHE_DIR}/downloads/zlib-${ZLIB_VERSION}.tar.gz" -C "${source_dir}"
    (
      cd "${source_dir}/zlib-${ZLIB_VERSION}"
      run_with_compiler "${host}" ./configure --prefix="${prefix}" --static
      make -j"${FLAG_JOBS}"
      make install
    )
    touch "${prefix}/.ktools-zlib-complete"
    BUILD_OUTPUT_PENDING=1
  fi

  if [ -f "${prefix}/.ktools-jpeg-complete" ]; then
    print_separator_if_build_output
    print_step_dotted 'Building libjpeg' "${target}"
    print_step_skipped 'Already built'
  else
    print_separator_if_build_output
    print_step 'Building libjpeg' "${target}"
    printf '\n'
    print_separator
    tar -xzf "${CACHE_DIR}/downloads/jpegsrc.v${JPEG_VERSION}.tar.gz" -C "${source_dir}"
    (
      cd "${source_dir}/jpeg-${JPEG_VERSION}"
      run_with_compiler "${host}" ./configure \
        ${host_args[@]+"${host_args[@]}"} \
        --prefix="${prefix}" \
        --enable-static \
        --disable-shared
      make -j"${FLAG_JOBS}"
      make install
    )
    touch "${prefix}/.ktools-jpeg-complete"
    BUILD_OUTPUT_PENDING=1
  fi

  if [ -f "${prefix}/.ktools-png-complete" ]; then
    print_separator_if_build_output
    print_step_dotted 'Building libpng' "${target}"
    print_step_skipped 'Already built'
  else
    print_separator_if_build_output
    print_step 'Building libpng' "${target}"
    printf '\n'
    print_separator
    tar -xzf "${CACHE_DIR}/downloads/libpng-${LIBPNG_VERSION}.tar.gz" -C "${source_dir}"
    (
      cd "${source_dir}/libpng-${LIBPNG_VERSION}"
      CPPFLAGS="-I${prefix}/include" \
        LDFLAGS="-L${prefix}/lib" \
        run_with_compiler "${host}" ./configure \
        ${host_args[@]+"${host_args[@]}"} \
        --prefix="${prefix}" \
        --enable-static \
        --disable-shared \
        --with-zlib-prefix="${prefix}"
      make -j"${FLAG_JOBS}"
      make install
    )
    touch "${prefix}/.ktools-png-complete"
    BUILD_OUTPUT_PENDING=1
  fi

  build_libzip "${work_dir}" "${prefix}" "${host}"

  if [ -f "${prefix}/.ktools-imagemagick-complete" ]; then
    print_separator_if_build_output
    print_step_dotted 'Building ImageMagick' "${target}"
    print_step_skipped 'Already built'
  else
    print_separator_if_build_output
    print_step 'Building ImageMagick' "${IMAGEMAGICK_VERSION} → ${target}"
    printf '\n'
    print_separator
    git clone -b "${IMAGEMAGICK_VERSION}" --depth 1 \
      https://github.com/ImageMagick/ImageMagick.git \
      "${source_dir}/ImageMagick"
    (
      cd "${source_dir}/ImageMagick"
      if grep -q '^#if defined(D_LOSSLESS_SUPPORTED)$' coders/jpeg.c; then
        sed -i.bak 's/^#if defined(D_LOSSLESS_SUPPORTED)$/#if !defined(LIBJPEG_TURBO_VERSION_NUMBER) \&\& defined(D_LOSSLESS_SUPPORTED)/' coders/jpeg.c
      fi
      if grep -q '^#if !defined(C_LOSSLESS_SUPPORTED)$' coders/jpeg.c; then
        sed -i.bak 's/^#if !defined(C_LOSSLESS_SUPPORTED)$/#if !defined(C_LOSSLESS_SUPPORTED) || defined(LIBJPEG_TURBO_VERSION_NUMBER)/' coders/jpeg.c
      fi
      if [ ! -x ./configure ]; then
        autoreconf -fi
      fi

      help="$(./configure --help)"
      add_imagemagick_flag() {
        if printf '%s\n' "${help}" | grep -- "$1" > /dev/null; then
          flags+=("$2")
        fi
      }
      add_imagemagick_flag '--without-modules' '--without-modules'
      add_imagemagick_flag '--disable-openmp' '--disable-openmp'
      add_imagemagick_flag '--disable-opencl' '--disable-opencl'
      add_imagemagick_flag '--disable-deprecated' '--disable-deprecated'
      add_imagemagick_flag '--disable-docs' '--disable-docs'
      add_imagemagick_flag '--without-threads' '--without-threads'
      add_imagemagick_flag '--with-quantum-depth' '--with-quantum-depth=16'
      add_imagemagick_flag '--enable-hdri' '--enable-hdri'
      add_imagemagick_flag '--without-perl' '--without-perl'
      add_imagemagick_flag '--without-x' '--without-x'
      add_imagemagick_flag '--with-png' '--with-png'
      add_imagemagick_flag '--with-jpeg' '--with-jpeg'
      add_imagemagick_flag '--with-zlib' '--with-zlib'
      for optional in bzlib lzma zstd xml tiff webp heic raw openjp2 lcms \
        pango fontconfig freetype djvu jbig openexr fftw gslib gvc lqr \
        raqm rsvg wmf jxl zip; do
        add_imagemagick_flag "--without-${optional}" "--without-${optional}"
      done

      PKG_CONFIG_PATH="${prefix}/lib/pkgconfig" \
        PKG_CONFIG_LIBDIR="${prefix}/lib/pkgconfig" \
        CPPFLAGS="-I${prefix}/include" \
        LDFLAGS="-L${prefix}/lib" \
        run_with_compiler "${host}" ./configure \
        ${host_args[@]+"${host_args[@]}"} \
        --prefix="${prefix}" \
        --disable-shared \
        --enable-static \
        --disable-dependency-tracking \
        ${flags[@]+"${flags[@]}"}
      make -j"${FLAG_JOBS}"
      make install
    )
    touch "${prefix}/.ktools-imagemagick-complete"
    BUILD_OUTPUT_PENDING=1
  fi
}

get_magick_lib() {
  local prefix="$1"
  local stem="$2"
  local found=''
  local matches=()

  shopt -s nullglob
  matches=("${prefix}/lib/lib${stem}-7.Q16"*.a)
  shopt -u nullglob
  found="${matches[0]:-}"
  [ -n "${found}" ] || die "missing ${stem} in ${prefix}"
  printf '%s\n' "${found}"
}

get_png_lib() {
  local prefix="$1"
  if [ -f "${prefix}/lib/libpng16.a" ]; then
    printf '%s\n' "${prefix}/lib/libpng16.a"
  else
    printf '%s\n' "${prefix}/lib/libpng.a"
  fi
}

build_ktools() {
  local prefix="$1"
  local build_dir="$2"
  local host="$3"
  local magickpp magickwand magickcore png jpeg zlib zip library
  local standard_libraries=''
  local linker_flags=''
  local processor='AMD64'
  local -a args=()

  magickpp="$(get_magick_lib "${prefix}" 'Magick++')"
  magickwand="$(get_magick_lib "${prefix}" 'MagickWand')"
  magickcore="$(get_magick_lib "${prefix}" 'MagickCore')"
  png="$(get_png_lib "${prefix}")"
  jpeg="${prefix}/lib/libjpeg.a"
  zlib="${prefix}/lib/libz.a"
  zip="${prefix}/lib/libzip.a"
  for library in "${png}" "${jpeg}" "${zlib}" "${zip}"; do
    [ -f "${library}" ] || die "missing static dependency '${library}'"
  done

  standard_libraries="${png} ${jpeg} ${zlib} -lm"
  if [ -n "${host}" ]; then
    standard_libraries+=" -lpthread -lurlmon -lws2_32 -lgdi32 -luser32 -lole32 -loleaut32 -luuid -lbcrypt"
    linker_flags='-static'
  elif [[ "${target}" == linux-* ]]; then
    standard_libraries+=' -pthread'
    linker_flags='-static'
  fi

  args=(
    -S "${ROOT_DIR}"
    -B "${build_dir}"
    -DCMAKE_BUILD_TYPE=Release
    -DDISABLE_CPU_EXTENSIONS=ON
    -DBUNDLED_DEPENDENCIES=OFF
    -DBUILD_SQUISH_WITH_OPENMP=OFF
    -DBUILD_SQUISH_WITH_SSE2=OFF
    -DBUILD_SQUISH_WITH_ALTIVEC=OFF
    -DCMAKE_PREFIX_PATH="${prefix}"
    -DLIBZIP_INCLUDE_DIR="${prefix}/include"
    -DLIBZIP_LIBRARY="${zip}"
    -DZLIB_INCLUDE_DIR="${prefix}/include"
    -DZLIB_LIBRARY="${zlib}"
    -DImageMagick_Magick++_LIBRARY="${magickpp}"
    -DImageMagick_MagickWand_LIBRARY="${magickwand}"
    -DImageMagick_MagickCore_LIBRARY="${magickcore}"
    -DImageMagick_INCLUDE_DIRS="${prefix}/include/ImageMagick-7"
    -DImageMagick_MagickCore_INCLUDE_DIR="${prefix}/include/ImageMagick-7"
    -DImageMagick_MagickWand_INCLUDE_DIR="${prefix}/include/ImageMagick-7"
    "-DCMAKE_CXX_STANDARD_LIBRARIES=${standard_libraries}"
  )
  if [ -n "${linker_flags}" ]; then
    args+=("-DCMAKE_EXE_LINKER_FLAGS=${linker_flags}")
  fi
  if [ -n "${host}" ]; then
    if [ "${target}" = 'windows-arm64' ]; then
      processor='ARM64'
    fi
    args+=(
      -DCMAKE_SYSTEM_NAME=Windows
      "-DCMAKE_SYSTEM_PROCESSOR=${processor}"
      "-DCMAKE_C_COMPILER=$(command -v "$(get_cross_tool_name "${host}" cc)")"
      "-DCMAKE_CXX_COMPILER=$(command -v "$(get_cross_tool_name "${host}" cxx)")"
      "-DCMAKE_RC_COMPILER=$(command -v "$(get_cross_tool_name "${host}" windres)")"
      "-DCMAKE_AR=$(command -v "$(get_cross_tool_name "${host}" ar)")"
      "-DCMAKE_RANLIB=$(command -v "$(get_cross_tool_name "${host}" ranlib)")"
      "-DCMAKE_FIND_ROOT_PATH=${prefix}"
      -DCMAKE_FIND_ROOT_PATH_MODE_PROGRAM=NEVER
      -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY
      -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY
      -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=ONLY
    )
  elif [[ "${target}" == macos-* ]]; then
    args+=("-DCMAKE_OSX_ARCHITECTURES=${target#macos-}")
    if [ "${target#macos-}" = 'arm64' ]; then
      args+=(-DCMAKE_OSX_DEPLOYMENT_TARGET=11.0)
    else
      args+=(-DCMAKE_OSX_DEPLOYMENT_TARGET=10.15)
    fi
  fi

  print_separator_if_build_output
  print_step 'Configuring ktools' "${target}"
  printf '\n'
  print_separator
  PKG_CONFIG_PATH="${prefix}/lib/pkgconfig" \
    PKG_CONFIG_LIBDIR="${prefix}/lib/pkgconfig" \
    CMAKE_POLICY_VERSION_MINIMUM=3.5 \
    cmake "${args[@]}"
  grep -Fq "${zip}" "${build_dir}/CMakeCache.txt" \
    || die 'CMake did not select the target static libzip library'
  grep -q '^#define HAVE_LIBZIP' "${build_dir}/config.h" \
    || die 'CMake did not enable ZIP support'
  print_separator
  cmake --build "${build_dir}" --target ktech krane --parallel "${FLAG_JOBS}"
}

write_tiny_png() {
  python3 - "$1" << 'PY'
import struct
import sys
import zlib

path = sys.argv[1]
width = height = 8
raw = b"".join(
    b"\x00" + bytes([row, 80, 255 - row, 200]) * width for row in range(height)
)

def chunk(tag, data):
    crc = zlib.crc32(tag + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

png = b"\x89PNG\r\n\x1a\n"
png += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
png += chunk(b"IDAT", zlib.compress(raw))
png += chunk(b"IEND", b"")
with open(path, "wb") as handle:
    handle.write(png)
PY
}

write_tiny_zip() {
  python3 - "$1" "$2" << 'PY'
import sys
import zipfile

with zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED) as archive:
    archive.write(sys.argv[1], "nested/atlas-0.tex")
PY
}

assert_static_linux() {
  local binary="$1"
  local listing=''

  listing="$(file "${binary}")"
  printf '%s\n' "${listing}" | grep -q 'statically linked' \
    || die "${binary} is not statically linked"
}

assert_static_macos_dependencies() {
  local binary="$1"
  local unexpected=''

  unexpected="$(otool -L "${binary}" | awk 'NR > 1 { print $1 }' \
    | grep -Ev '^(/System/Library/|/System/Volumes/|/usr/lib/)' || true)"
  if [ -n "${unexpected}" ]; then
    printf '%s\n' "${unexpected}" >&2
    die "${binary} links a non-system dynamic library"
  fi
}

assert_windows_system_dlls() {
  local binary="$1"
  local host="${MINGW_HOST}"
  local allowed='^(KERNEL32|KERNELBASE|USER32|GDI32|ADVAPI32|SHELL32|COMDLG32|COMCTL32|ole32|OLEAUT32|WS2_32|WINMM|bcrypt|msvcrt|ucrtbase|urlmon|api-ms-win-).*\.dll$'
  local unexpected=''

  if [ "${target}" = 'windows-arm64' ]; then
    host="${MINGW_ARM64_HOST}"
  fi
  unexpected="$("$(get_cross_tool_name "${host}" objdump)" -p "${binary}" \
    | awk '/DLL Name/ { print $3 }' \
    | grep -Eiv "${allowed}" || true)"
  if [ -n "${unexpected}" ]; then
    printf '%s\n' "${unexpected}" >&2
    die "${binary} imports a non-system DLL"
  fi
}

assert_windows_architecture() {
  local binary="$1"
  local expected="$2"
  local host="${MINGW_HOST}"
  local objdump=''
  local details=''

  if [ "${target}" = 'windows-arm64' ]; then
    host="${MINGW_ARM64_HOST}"
  fi
  objdump="$(get_cross_tool_name "${host}" objdump)"
  case "${expected}" in
    ARM64)
      details="$("${objdump}" -p "${binary}")" \
        || die "could not inspect Windows ARM64 executable '${binary}'"
      printf '%s\n' "${details}" | grep -Eiq 'file format coff-arm64$' \
        || die "${binary} is not a Windows ARM64 executable"
      ;;
    AMD64)
      details="$("${objdump}" -f "${binary}")"
      printf '%s\n' "${details}" | grep -Eiq 'architecture: i386:x86-64|file format pei-x86-64' \
        || die "${binary} is not a Windows amd64 executable"
      ;;
  esac
}

assert_libzip_has_no_optional_codec_dependencies() {
  local prefix="$1"
  local archive="${prefix}/lib/libzip.a"
  local undefined_symbols=''
  local unexpected_symbols=''

  [ -f "${archive}" ] || die "target libzip archive is missing '${archive}'"
  undefined_symbols="$(nm -u "${archive}")" \
    || die "could not inspect target libzip archive '${archive}'"
  unexpected_symbols="$(printf '%s\n' "${undefined_symbols}" \
    | grep -E '(^|[[:space:]])_?(BZ2_|lzma_|ZSTD_)' || true)"

  if [ -n "${unexpected_symbols}" ]; then
    printf '%s\n' "${unexpected_symbols}" >&2
    die "${archive} has unresolved optional codec dependencies; preserve the cache at ${prefix%/prefix}, move it aside, then rerun the updated build script"
  fi
}

run_smoke_checks() {
  local binary_dir="$1"
  local smoke_dir="$2"

  mkdir -p "${smoke_dir}" || return $?
  write_tiny_png "${smoke_dir}/tiny.png" || return $?
  "${binary_dir}/ktech" "${smoke_dir}/tiny.png" "${smoke_dir}/atlas-0.tex" \
    || return $?
  if [ ! -s "${smoke_dir}/atlas-0.tex" ]; then
    return 1
  fi
  write_tiny_zip "${smoke_dir}/atlas-0.tex" "${smoke_dir}/atlas.zip" || return $?
  "${binary_dir}/ktech" "${smoke_dir}/atlas.zip/nested/atlas-0.tex" \
    "${smoke_dir}/roundtrip.png" || return $?
  if [ ! -s "${smoke_dir}/roundtrip.png" ]; then
    return 1
  fi
  TMPDIR="${smoke_dir}" bash "${ROOT_DIR}/test/test-zip-input.sh" \
    "${binary_dir}/ktech" || return $?
  "${binary_dir}/krane" --version > /dev/null || return $?
}

run_target_smoke_test() {
  local binary_dir="$1"
  local smoke_dir="${WORK_DIR}/smoke"
  local log_file="${smoke_dir}/smoke-test.log"
  local status

  mkdir -p "${smoke_dir}"
  print_step_dotted 'Smoke testing' "${target}"
  if run_smoke_checks "${binary_dir}" "${smoke_dir}" > "${log_file}" 2>&1; then
    print_step_success
  else
    status=$?
    print_step_failed
    print_separator
    cat "${log_file}" >&2
    return "${status}"
  fi
}

build_target() {
  local target_name="$1"
  local cache_dir="$2"
  local stage_dir="$3"
  local host=''
  local prefix="${cache_dir}/prefix"
  local owner_file="${prefix}/.ktools-prefix-owner"
  local complete_file=''
  local expected_complete=''
  local extension=''
  local build_dir=''

  target="${target_name}"
  BUILD_OUTPUT_PENDING=0
  CACHE_DIR="${cache_dir}"
  STAGE_DIR="${stage_dir}"
  expected_complete="$(build_target_signature "${target_name}")"
  ensure_cache_manifest "${CACHE_DIR}" "${target}"
  if [ "${target}" = 'windows-amd64' ]; then
    host="${MINGW_HOST}"
  elif [ "${target}" = 'windows-arm64' ]; then
    host="${MINGW_ARM64_HOST}"
    WORK_DIR="$(mktemp -d "${CACHE_DIR}/work.XXXXXXXX")"
    prepare_llvm_mingw "${WORK_DIR}"
  elif [[ "${target}" == macos-* ]]; then
    if [ "${target#macos-}" = 'arm64' ]; then
      export MACOSX_DEPLOYMENT_TARGET=11.0
    else
      export MACOSX_DEPLOYMENT_TARGET=10.15
    fi
  fi

  complete_file="${prefix}/.ktools-dependencies-complete"
  if [ -f "${complete_file}" ]; then
    local existing_complete=''
    IFS= read -r existing_complete < "${complete_file}" || true
    [ "${existing_complete}" = "${expected_complete}" ] \
      || die "dependency cache has an unexpected version in '${prefix}'"
    print_step_dotted 'Checking dependency cache' "${target}"
    print_step_skipped 'Already built'
  else
    if [ -e "${prefix}" ]; then
      [ -f "${owner_file}" ] || die "refusing to use unowned dependency prefix '${prefix}'"
      local existing_owner=''
      IFS= read -r existing_owner < "${owner_file}" || true
      [ "${existing_owner}" = "${expected_complete}" ] \
        || die "dependency prefix '${prefix}' belongs to another build"
    else
      mkdir -p "${prefix}"
      printf '%s\n' "${expected_complete}" > "${owner_file}"
    fi
    if [ -z "${WORK_DIR}" ]; then
      WORK_DIR="$(mktemp -d "${CACHE_DIR}/work.XXXXXXXX")"
    fi
    build_dependencies "${WORK_DIR}" "${prefix}" "${host}"
    printf '%s\n' "${expected_complete}" > "${complete_file}"
  fi

  if [[ "${target}" == macos-* ]]; then
    assert_libzip_has_no_optional_codec_dependencies "${prefix}"
  fi

  if [ -z "${WORK_DIR}" ]; then
    WORK_DIR="$(mktemp -d "${CACHE_DIR}/work.XXXXXXXX")"
  fi
  build_dir="${WORK_DIR}/ktools-build"
  build_ktools "${prefix}" "${build_dir}" "${host}"

  mkdir -p "${stage_dir}"
  extension="$(get_target_extension "${target}")"
  install -m 0755 "${build_dir}/ktech${extension}" "${stage_dir}/ktech${extension}"
  install -m 0755 "${build_dir}/krane${extension}" "${stage_dir}/krane${extension}"
  case "${target}" in
    linux-*) strip "${stage_dir}/ktech" "${stage_dir}/krane" ;;
    windows-*) "$(get_cross_tool_name "${host}" strip)" "${stage_dir}/ktech.exe" "${stage_dir}/krane.exe" ;;
    macos-*) strip -x "${stage_dir}/ktech" "${stage_dir}/krane" ;;
  esac

  print_separator
  print_step_dotted 'Checking binary dependencies' "${target}"
  case "${target}" in
    linux-*)
      assert_static_linux "${stage_dir}/ktech"
      assert_static_linux "${stage_dir}/krane"
      ;;
    windows-*)
      if [ "${target}" = 'windows-arm64' ]; then
        assert_windows_architecture "${stage_dir}/ktech.exe" ARM64
        assert_windows_architecture "${stage_dir}/krane.exe" ARM64
      else
        assert_windows_architecture "${stage_dir}/ktech.exe" AMD64
        assert_windows_architecture "${stage_dir}/krane.exe" AMD64
      fi
      assert_windows_system_dlls "${stage_dir}/ktech.exe"
      assert_windows_system_dlls "${stage_dir}/krane.exe"
      ;;
    macos-*)
      assert_static_macos_dependencies "${stage_dir}/ktech"
      assert_static_macos_dependencies "${stage_dir}/krane"
      ;;
  esac
  print_step_success

  if [ "${FLAG_SMOKE}" = '1' ]; then
    case "${target}" in
      linux-* | macos-*) run_target_smoke_test "${stage_dir}" ;;
      windows-*) ;;
    esac
  fi
}

prepare_stage_dir() {
  STAGE_DIR="$(mktemp -d "${OUTPUT_DIR}/.ktools-build-$1.XXXXXXXX")"
  STAGING_DIRS+=("${STAGE_DIR}")
}

cleanup() {
  local stage=''

  if [ -n "${WORK_DIR}" ] && [ -d "${WORK_DIR}" ]; then
    case "${WORK_DIR}" in
      "${CACHE_DIR}"/work.*) rm -rf -- "${WORK_DIR}" ;;
    esac
  fi
  for stage in ${STAGING_DIRS[@]+"${STAGING_DIRS[@]}"}; do
    if [ -d "${stage}" ]; then
      case "${stage}" in
        "${OUTPUT_DIR}"/.ktools-build-*) rm -rf -- "${stage}" ;;
      esac
    fi
  done
}

get_container_runtime() {
  require_cmds docker
  docker info > /dev/null 2>&1 || die 'Docker daemon is not available'
  printf '%s\n' docker
}

run_container() {
  local target_name="$1"
  local cache_dir="$2"
  local stage_dir="$3"
  local platform='linux/amd64'
  local runtime=''
  local uid gid
  local -a terminal_environment=()

  runtime="$(get_container_runtime)"
  if [ "${target_name}" = 'linux-arm64' ]; then
    platform='linux/arm64'
  fi
  uid="$(id -u)"
  gid="$(id -g)"
  if [ -n "${TERM:-}" ]; then
    terminal_environment+=(-e "TERM=${TERM}")
  fi
  if [ -n "${TERM_PROGRAM:-}" ]; then
    terminal_environment+=(-e "TERM_PROGRAM=${TERM_PROGRAM}")
  fi

  print_step 'Starting build container' "${CONTAINER_IMAGE} (${platform})"
  printf '\n'
  print_separator
  # shellcheck disable=SC2016
  "${runtime}" run --rm --tty --platform "${platform}" \
    -v "${ROOT_DIR}:/src:ro" \
    -v "${cache_dir}:/cache" \
    -v "${stage_dir}:/stage" \
    "${terminal_environment[@]}" \
    -e "KTOOLS_TARGET=${target_name}" \
    -e "KTOOLS_JOBS=${FLAG_JOBS}" \
    -e "KTOOLS_SMOKE=${FLAG_SMOKE}" \
    -e "KTOOLS_UID=${uid}" \
    -e "KTOOLS_GID=${gid}" \
    -e "NO_COLOR=${NO_COLOR}" \
    -e "IMAGEMAGICK_VERSION=${IMAGEMAGICK_VERSION}" \
    "${CONTAINER_IMAGE}" bash /src/bin/build.sh --container-bootstrap
}

bootstrap_container() {
  local packages=(autoconf automake build-essential ca-certificates cmake curl file git libtool pkg-config python3 util-linux xz-utils)

  export DEBIAN_FRONTEND=noninteractive
  if [ "${KTOOLS_TARGET}" = 'windows-amd64' ]; then
    packages+=(binutils-mingw-w64-x86-64 g++-mingw-w64-x86-64)
  fi
  apt-get update
  print_separator
  apt-get install -y --no-install-recommends "${packages[@]}"
  print_separator
  exec setpriv --reuid="${KTOOLS_UID}" --regid="${KTOOLS_GID}" --clear-groups \
    env KTOOLS_TARGET="${KTOOLS_TARGET}" KTOOLS_JOBS="${KTOOLS_JOBS}" \
    KTOOLS_SMOKE="${KTOOLS_SMOKE:-0}" \
    IMAGEMAGICK_VERSION="${IMAGEMAGICK_VERSION}" \
    KTOOLS_CACHE_DIR=/cache KTOOLS_STAGE_DIR=/stage \
    bash /src/bin/build.sh --internal
}

validate_target_environment() {
  local target_name=''
  local need_container='0'

  for target_name in "${TARGETS[@]}"; do
    case "${target_name}" in
      linux-* | windows-*)
        case "${HOST_SYSTEM}" in
          Linux | Darwin) need_container='1' ;;
          *) die "${target_name} requires a Linux or macOS host with Docker" ;;
        esac
        ;;
      macos-*)
        [ "${HOST_SYSTEM}" = 'Darwin' ] \
          || die "${target_name} must be built on a macOS host"
        [ "${target_name#macos-}" = "${HOST_ARCH}" ] \
          || die "${target_name} must be built natively on a ${target_name#macos-} Mac"
        ;;
    esac
  done

  if [ "${need_container}" = '1' ]; then
    get_container_runtime > /dev/null
  fi

  for target_name in "${TARGETS[@]}"; do
    case "${target_name}" in
      macos-*)
        for command_name in cmake curl git make autoreconf automake pkg-config \
          python3 file otool strip xz; do
          is_installed "${command_name}" \
            || die "macOS build prerequisite is missing '${command_name}'"
        done
        if ! command -v xcode-select > /dev/null 2>&1 \
          || ! xcode-select -p > /dev/null 2>&1; then
          die 'Xcode Command Line Tools are required for macOS builds'
        fi
        ;;
    esac
  done
}

publish_target() {
  local target_name="$1"
  local stage_dir="$2"
  local extension
  local output_target_dir="${OUTPUT_DIR}/${target_name}"
  local binary
  local output_file=''

  extension="$(get_target_extension "${target_name}")"
  mkdir -p "${output_target_dir}"
  for binary in "ktech${extension}" "krane${extension}"; do
    output_file="${output_target_dir}/${binary}"
    if [ -e "${output_file}" ] || [ -L "${output_file}" ]; then
      [ -f "${output_file}" ] && [ ! -L "${output_file}" ] \
        || die "refusing to replace non-regular output '${output_file}'"
      [ "${FLAG_FORCE}" = '1' ] \
        || die "refusing to replace existing output '${output_file}'"
    fi
    [ -s "${stage_dir}/${binary}" ] || die "build did not produce ${binary}"
  done
  for binary in "ktech${extension}" "krane${extension}"; do
    if [ "${FLAG_FORCE}" = '1' ]; then
      mv -f -- "${stage_dir}/${binary}" "${output_target_dir}/${binary}" \
        || die "could not publish ${output_target_dir}/${binary}"
    else
      ln "${stage_dir}/${binary}" "${output_target_dir}/${binary}" \
        || die "could not publish ${output_target_dir}/${binary}"
    fi
  done
  if [[ "${target_name}" != macos-* ]]; then
    print_separator
  fi
  print_step 'Built' "${target_name} → ${output_target_dir}"
  printf '\n'
}

if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0
fi

if [ "${1:-}" = '--container-bootstrap' ]; then
  [ "$#" -eq 1 ] || die 'container bootstrap accepts no arguments'
  bootstrap_container
  exit 0
fi

if [ "${1:-}" = '--internal' ]; then
  [ "$#" -eq 1 ] || die 'internal build accepts no arguments'
  [ -n "${KTOOLS_TARGET:-}" ] || die 'internal build target was not provided'
  FLAG_JOBS="${KTOOLS_JOBS:-1}"
  [[ "${FLAG_JOBS}" =~ ^[0-9]+$ ]] && [ "${FLAG_JOBS}" -gt 0 ] \
    || die 'internal build job count is invalid'
  FLAG_SMOKE="${KTOOLS_SMOKE:-0}"
  case "${FLAG_SMOKE}" in
    0 | 1) ;;
    *) die 'internal build smoke flag is invalid' ;;
  esac
  CACHE_DIR="${KTOOLS_CACHE_DIR:-}"
  STAGE_DIR="${KTOOLS_STAGE_DIR:-}"
  [ -n "${CACHE_DIR}" ] && [ -n "${STAGE_DIR}" ] \
    || die 'internal build paths were not provided'
  trap cleanup EXIT
  trap interrupt SIGINT
  build_target "${KTOOLS_TARGET}" "${CACHE_DIR}" "${STAGE_DIR}"
  exit 0
fi

while [ "$#" -gt 0 ]; do
  case "$1" in
    -c | --clean) FLAG_CLEAN='1' ;;
    -f | --force) FLAG_FORCE='1' ;;
    -s | --smoke) FLAG_SMOKE='1' ;;
    -j=* | --jobs=*) set_flag_jobs "${1#*=}" ;;
    -j | --jobs)
      set_flag_jobs "${2:-}"
      shift
      ;;
    -o=* | --output=*) set_flag_output "${1#*=}" ;;
    -o | --output)
      set_flag_output "${2:-}"
      shift
      ;;
    -t=* | --target=*) add_flag_target "${1#*=}" ;;
    -t | --target)
      add_flag_target "${2:-}"
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*)
      die 'unrecognized flag'
      ;;
    *)
      die "unrecognized argument '$1'"
      ;;
  esac
  shift
done

readonly FLAG_CLEAN
readonly FLAG_FORCE
readonly FLAG_SMOKE
readonly FLAG_OUTPUT
readonly FLAG_TARGETS

if [ -z "${FLAG_JOBS}" ]; then
  if is_installed nproc; then
    FLAG_JOBS="$(($(nproc) > 1 ? $(nproc) / 2 : 1))"
  elif is_installed sysctl; then
    FLAG_JOBS="$(sysctl -n hw.ncpu)"
  else
    FLAG_JOBS='1'
  fi
fi
readonly FLAG_JOBS

resolve_targets
validate_target_environment
OUTPUT_DIR="$(resolve_absolute_output_dir "${FLAG_OUTPUT}")"
assert_output_paths
trap cleanup EXIT
trap interrupt SIGINT
if [ "${FLAG_CLEAN}" = '1' ]; then
  for target in "${TARGETS[@]}"; do
    cache_dir="$(get_target_cache_dir "${target}")"
    validate_clean_cache "${cache_dir}" "${target}"
  done
  clean_target_caches
fi

for target in "${TARGETS[@]}"; do
  cache_dir="$(get_target_cache_dir "${target}")"
  ensure_cache_manifest "${cache_dir}" "${target}"
done

first_target='1'
for target in "${TARGETS[@]}"; do
  if [ "${first_target}" = '0' ]; then
    print_separator
  fi
  first_target='0'
  cache_dir="$(get_target_cache_dir "${target}")"
  prepare_stage_dir "${target}"
  case "${target}" in
    macos-*) build_target "${target}" "${cache_dir}" "${STAGE_DIR}" ;;
    *) run_container "${target}" "${cache_dir}" "${STAGE_DIR}" ;;
  esac
  publish_target "${target}" "${STAGE_DIR}"
done
complete 2 'Build completed'
