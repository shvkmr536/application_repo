#!/bin/bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
EXTERNAL_FILE="${REPO_ROOT}/s3_externals.txt"
CACHE_DIR="${REPO_ROOT}/.deps_cache"
TMP_DIR="${CACHE_DIR}/tmp"

CLEAN=0
FORCE=0
ONLY_PATH=""

mkdir -p "${CACHE_DIR}" "${TMP_DIR}"

log() {
  printf '[INFO] %s\n' "$*"
}

warn() {
  printf '[WARN] %s\n' "$*" >&2
}

err() {
  printf '[ERROR] %s\n' "$*" >&2
}

usage() {
  cat <<EOF
Usage: $0 [options]

Options:
  --clean         Remove target before fetching
  --force         Force re-fetch even if already fetched before
  --only PATH     Fetch only one target path from s3_externals.txt
  --file FILE     Use a different external definition file
  -h, --help      Show help

Examples:
  $0
  $0 --clean
  $0 --force
  $0 --only user/binaries/libjpeg
  $0 --file /path/to/s3_externals.txt
EOF
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    err "Required command not found: $1"
    exit 1
  }
}

abs_target() {
  local rel="$1"
  printf '%s/%s' "${REPO_ROOT}" "${rel}"
}

safe_name() {
  local s="$1"
  s="${s//\//__}"
  s="${s// /_}"
  printf '%s' "$s"
}

marker_file() {
  local target_rel="$1"
  printf '%s/.%s.fetched' "${CACHE_DIR}" "$(safe_name "${target_rel}")"
}

clean_target() {
  local target="$1"
  if [[ -e "${target}" ]]; then
    log "Cleaning target: ${target}"
    rm -rf "${target}"
  fi
}

write_marker() {
  local target_rel="$1"
  local source="$2"
  local type="$3"

  cat > "$(marker_file "$target_rel")" <<EOF
target=${target_rel}
source=${source}
type=${type}
fetched_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
EOF
}

is_already_fetched() {
  local target_rel="$1"
  [[ -f "$(marker_file "$target_rel")" ]]
}

is_archive_path() {
  local path="$1"
  case "${path}" in
    *.tar|*.tar.gz|*.tgz|*.tar.xz|*.txz|*.tar.bz2|*.tbz2|*.zip)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

download_archive() {
  local s3_path="$1"
  local out_file="$2"

  log "Downloading archive:"
  log "  from: ${s3_path}"
  log "  to  : ${out_file}"

  aws s3 cp "${s3_path}" "${out_file}"
}

extract_archive() {
  local archive="$1"
  local target="$2"

  mkdir -p "${target}"

  case "${archive}" in
    *.tar.gz|*.tgz)
      log "Extracting tar.gz into ${target}"
      tar -xzf "${archive}" -C "${target}"
      ;;
    *.tar.xz|*.txz)
      log "Extracting tar.xz into ${target}"
      tar -xJf "${archive}" -C "${target}"
      ;;
    *.tar.bz2|*.tbz2)
      log "Extracting tar.bz2 into ${target}"
      tar -xjf "${archive}" -C "${target}"
      ;;
    *.tar)
      log "Extracting tar into ${target}"
      tar -xf "${archive}" -C "${target}"
      ;;
    *.zip)
      require_cmd unzip
      log "Extracting zip into ${target}"
      unzip -q "${archive}" -d "${target}"
      ;;
    *)
      err "Unsupported archive type: ${archive}"
      exit 1
      ;;
  esac
}

fetch_dir() {
  local target_rel="$1"
  local s3_path="$2"
  local target
  target="$(abs_target "${target_rel}")"

  if [[ "${CLEAN}" -eq 1 ]]; then
    clean_target "${target}"
  fi

  mkdir -p "${target}"

  log "Syncing directory dependency"
  log "  from: ${s3_path}"
  log "  to  : ${target}"

  aws s3 sync "${s3_path}" "${target}" --delete

  write_marker "${target_rel}" "${s3_path}" "dir"
}

fetch_archive() {
  local target_rel="$1"
  local s3_path="$2"
  local target archive_name local_archive

  target="$(abs_target "${target_rel}")"
  archive_name="$(basename "${s3_path}")"
  local_archive="${TMP_DIR}/${archive_name}"

  if [[ "${CLEAN}" -eq 1 ]]; then
    clean_target "${target}"
  fi

  mkdir -p "${target}"
  rm -f "${local_archive}"

  log "Fetching archive dependency"
  download_archive "${s3_path}" "${local_archive}"
  extract_archive "${local_archive}" "${target}"

  write_marker "${target_rel}" "${s3_path}" "archive"
}

process_dep() {
  local target_rel="$1"
  local s3_path="$2"

  if [[ -n "${ONLY_PATH}" && "${ONLY_PATH}" != "${target_rel}" ]]; then
    return 0
  fi

  if [[ "${FORCE}" -eq 0 && "${CLEAN}" -eq 0 ]] && is_already_fetched "${target_rel}"; then
    log "Skipping ${target_rel}: already fetched (use --force to re-fetch)"
    return 0
  fi

  if is_archive_path "${s3_path}"; then
    fetch_archive "${target_rel}" "${s3_path}"
  else
    fetch_dir "${target_rel}" "${s3_path}"
  fi
}

parse_external_file() {
  local file="$1"
  local line_no=0

  [[ -f "${file}" ]] || {
    err "Dependency file not found: ${file}"
    exit 1
  }

  while IFS= read -r line || [[ -n "$line" ]]; do
    line_no=$((line_no + 1))

    # trim leading/trailing whitespace
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"

    # skip blank lines and comments
    [[ -z "${line}" ]] && continue
    [[ "${line}" == \#* ]] && continue

    # split into: target + source
    local target_rel s3_path
    target_rel="$(printf '%s\n' "${line}" | awk '{print $1}')"
    s3_path="$(printf '%s\n' "${line}" | awk '{print $2}')"

    if [[ -z "${target_rel}" || -z "${s3_path}" ]]; then
      err "Invalid entry at ${file}:${line_no}"
      err "Expected: <target_path> <s3_path>"
      exit 1
    fi

    if [[ "${s3_path}" != s3://* ]]; then
      err "Invalid S3 path at ${file}:${line_no}: ${s3_path}"
      exit 1
    fi

    process_dep "${target_rel}" "${s3_path}"
  done < "${file}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --clean)
      CLEAN=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    --only)
      ONLY_PATH="${2:-}"
      [[ -n "${ONLY_PATH}" ]] || {
        err "--only requires a target path"
        exit 1
      }
      shift 2
      ;;
    --file)
      EXTERNAL_FILE="${2:-}"
      [[ -n "${EXTERNAL_FILE}" ]] || {
        err "--file requires a file path"
        exit 1
      }
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      err "Unknown argument: $1"
      usage
      exit 1
      ;;
  esac
done

require_cmd aws
require_cmd tar
require_cmd awk

log "Repo root: ${REPO_ROOT}"
log "Dependency file: ${EXTERNAL_FILE}"

parse_external_file "${EXTERNAL_FILE}"

log "Dependency fetch complete."
