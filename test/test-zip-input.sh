#!/usr/bin/env bash
#
# Integration tests for ktech zip virtual-path inputs.
#
# Usage:
#   test-zip-input.sh <ktech-binary>
#
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "${BASE_DIR}/.." && pwd -P)"
root="${ROOT_DIR}"

# shellcheck disable=SC1091
source "${ROOT_DIR}/bin/common.sh"

NO_COLOR="${NO_COLOR:-0}"

if [ "$#" -ne 1 ]; then
  usage
  exit 2
fi

binary="$1"
case "${binary}" in
  /*) ;;
  *) binary="${PWD}/${binary}" ;;
esac

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/.zip-input.XXXXXXXX")"
trap 'rm -rf -- "${work_dir}"' EXIT

python3 - "${root}/test/src/minimap_atlas.tex" "${work_dir}" << 'PY'
import sys
import zipfile

tex_path, work_dir = sys.argv[1:]
with open(tex_path, "rb") as source:
    tex_data = source.read()

if b"\0" not in tex_data:
    raise SystemExit("TEX fixture does not contain binary NUL bytes")

for name, compression in (("stored", zipfile.ZIP_STORED),
                          ("deflated", zipfile.ZIP_DEFLATED)):
    with zipfile.ZipFile(f"{work_dir}/{name}.zip", "w", compression) as archive:
        archive.writestr("nested/minimap_atlas.tex", tex_data)

with zipfile.ZipFile(f"{work_dir}/invalid.zip", "w", zipfile.ZIP_STORED) as archive:
    archive.writestr("nested/invalid.tex", b"not a KTEX file\0\xff")

with zipfile.ZipFile(f"{work_dir}/empty.zip", "w", zipfile.ZIP_STORED) as archive:
    archive.writestr("nested/empty.tex", b"")
PY

"${binary}" "${root}/test/src/minimap_atlas.tex" "${work_dir}/direct.png"

for compression in stored deflated; do
  "${binary}" "${work_dir}/${compression}.zip/nested/minimap_atlas.tex" \
    "${work_dir}/${compression}.png"
  test -s "${work_dir}/${compression}.png"
  cmp "${work_dir}/direct.png" "${work_dir}/${compression}.png"
done

assert_rejected_conversion() {
  local input="$1"
  local output="$2"
  local log="$3"

  if "${binary}" "${input}" "${output}" > "${log}" 2>&1; then
    printf 'ktech accepted invalid ZIP input: %s\n' "${input}" >&2
    exit 1
  fi
}

assert_rejected_conversion "${work_dir}/invalid.zip/nested/invalid.tex" \
  "${work_dir}/invalid.png" "${work_dir}/invalid.log"
assert_rejected_conversion "${work_dir}/empty.zip/nested/empty.tex" \
  "${work_dir}/empty.png" "${work_dir}/empty.log"
assert_rejected_conversion "${work_dir}/stored.zip/nested/missing.tex" \
  "${work_dir}/missing.png" "${work_dir}/missing.log"

printf 'ZIP input tests passed\n'
