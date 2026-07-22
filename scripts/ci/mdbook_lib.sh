#!/usr/bin/env bash
set -euo pipefail

DOCS_ROOT="${GITHUB_WORKSPACE:-$(pwd)}"

log() {
  echo "[ci] $*" >&2
}

ensure_cargo_path() {
  if [[ -n "${CARGO_HOME:-}" && -d "${CARGO_HOME}/bin" ]]; then
    export PATH="${CARGO_HOME}/bin:${PATH}"
    return
  fi
  if [[ -d "${HOME}/.cargo/bin" ]]; then
    export PATH="${HOME}/.cargo/bin:${PATH}"
  fi
}

cargo_installed_version() {
  local package="$1"
  if ! command -v cargo >/dev/null 2>&1; then
    return 1
  fi
  cargo install --list 2>/dev/null | awk -v package="$package" '
    $1 == package && $2 ~ /^v/ {
      version = $2
      sub(/^v/, "", version)
      sub(/:$/, "", version)
      print version
      exit
    }
  '
}

tool_version() {
  local cmd="$1"
  case "$cmd" in
    mdbook-pagetoc)
      cargo_installed_version "$cmd"
      ;;
    *)
      "$cmd" --version 2>/dev/null | awk '{print $NF}'
      ;;
  esac
}

print_tool_version() {
  local cmd="$1"
  ensure_cargo_path
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "$cmd not found"
    return 0
  fi

  local current
  current="$(tool_version "$cmd" || true)"
  if [[ -n "$current" ]]; then
    echo "$cmd $current"
  else
    echo "$cmd version unavailable"
  fi
}

retry_clone() {
  local url="$1"
  local dir="$2"
  local depth="${3:-1}"
  local branch_hint="${4:-}"
  local attempt
  for attempt in 1 2 3; do
    log "clone attempt $attempt: $url -> $dir"
    rm -rf "$dir"
    if timeout 30 git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 \
      clone --no-checkout --depth "$depth" ${branch_hint:+--branch "$branch_hint"} \
      "$url" "$dir"; then
      return 0
    fi
    log "clone failed, retrying..."
    sleep 10
  done
  return 1
}

fetch_ext_ref() {
  local repo="$1"
  local url="$2"
  local branch="$3"
  local depth="${4:-1}"
  if timeout 30 git -C "$repo" fetch --prune --tags --depth "$depth" "$url" \
    "+refs/heads/${branch}:refs/heads/${branch}"; then
    return 0
  fi
  log "warn: failed to fetch branch $branch from $url"
  return 1
}

ensure_local_branch() {
  local repo="$1"
  local branch="$2"
  if git -C "$repo" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
    git -C "$repo" branch -f "$branch" "origin/$branch"
  fi
}

clone_ext_repo() {
  local url="$1"
  local dir="$2"
  local branch_hint="${3:-}"
  local depth="${4:-1}"
  local cache_root="${EXT_GIT_CACHE_DIR:-$DOCS_ROOT/.ext-git-cache}"
  local cache_name
  cache_name="$(basename "$dir")"
  local cache_repo="$cache_root/$cache_name.git"
  local refs=()
  local branch

  mkdir -p "$cache_root"
  if [[ ! -d "$cache_repo/objects" ]]; then
    log "initialize ext git cache: $cache_repo"
    rm -rf "$cache_repo"
    git init --bare "$cache_repo"
  fi
  git -C "$cache_repo" remote remove origin >/dev/null 2>&1 || true
  git -C "$cache_repo" remote add origin "$url"

  refs+=(dev main)
  while IFS= read -r branch; do
    [[ -n "$branch" ]] || continue
    refs+=("$branch")
  done <<< "${VERSION_BRANCHES:-}"
  if [[ -n "$branch_hint" ]]; then
    refs+=("$branch_hint")
  fi

  for branch in "${refs[@]}"; do
    fetch_ext_ref "$cache_repo" "$url" "$branch" "$depth" || true
  done
  for branch in "$branch_hint" dev main "${refs[@]}"; do
    [[ -n "$branch" ]] || continue
    if git -C "$cache_repo" rev-parse --verify "refs/heads/$branch" >/dev/null 2>&1; then
      git -C "$cache_repo" symbolic-ref HEAD "refs/heads/$branch"
      break
    fi
  done

  rm -rf "$dir"
  if ! git clone --no-checkout "$cache_repo" "$dir"; then
    log "cache clone failed, falling back to remote clone"
    retry_clone "$url" "$dir" "$depth" "$branch_hint"
  fi
  git -C "$dir" remote set-url origin "$url"
  for branch in "${refs[@]}"; do
    if git -C "$cache_repo" rev-parse --verify "refs/heads/$branch" >/dev/null 2>&1; then
      git -C "$dir" update-ref "refs/remotes/origin/$branch" \
        "$(git -C "$cache_repo" rev-parse "refs/heads/$branch")"
    fi
  done

  # Detach HEAD so we can force-update local branches safely.
  git -C "$dir" checkout --detach
  ensure_local_branch "$dir" dev
  ensure_local_branch "$dir" main
  for branch in "${refs[@]}"; do
    ensure_local_branch "$dir" "$branch"
  done
}

is_shallow_repo() {
  local repo="$1"
  if git -C "$repo" rev-parse --is-shallow-repository >/dev/null 2>&1; then
    [[ "$(git -C "$repo" rev-parse --is-shallow-repository)" == "true" ]]
  else
    [[ -f "$repo/.git/shallow" ]]
  fi
}

unshallow_repo() {
  local repo="$1"
  if is_shallow_repo "$repo"; then
    log "unshallow repo: $repo"
    git -C "$repo" fetch --unshallow --tags origin
  fi
}

checkout_ref() {
  local repo_dir="$1"
  local ref="$2"
  if git -C "$repo_dir" show-ref --verify --quiet "refs/remotes/origin/$ref"; then
    git -C "$repo_dir" checkout --detach "origin/$ref"
  else
    git -C "$repo_dir" checkout --detach "$ref"
  fi
}

get_sha() {
  local repo="$1"
  local ref="$2"
  if git -C "$repo" rev-parse --verify "$ref" >/dev/null 2>&1; then
    git -C "$repo" rev-parse "$ref"
  else
    log "warn: missing $repo $ref, falling back to HEAD"
    git -C "$repo" rev-parse HEAD
  fi
}

pick_ref() {
  local repo="$1"
  shift
  local ref
  for ref in "$@"; do
    if git -C "$repo" rev-parse --verify "$ref" >/dev/null 2>&1; then
      echo "$ref"
      return 0
    fi
  done
  echo "HEAD"
}

ensure_tool_version() {
  local cmd="$1"
  local expected="$2"
  local install_cmd="$3"
  local force="${4:-false}"

  ensure_cargo_path

  if [[ "$force" == "true" ]] || ! command -v "$cmd" >/dev/null 2>&1; then
    log "installing $cmd ($expected)"
    eval "$install_cmd"
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "failed to install $cmd" >&2
      return 2
    fi
    return
  fi

  local current
  current="$(tool_version "$cmd" || true)"
  current="${current#v}"
  if [[ "$current" != "$expected" ]]; then
    log "$cmd version mismatch: have $current, want $expected"
    eval "$install_cmd"
  fi
}

create_worktree() {
  local repo="$1"
  local dir="$2"
  local ref="$3"
  rm -rf "$dir"
  git -C "$repo" worktree add -f "$dir" "$ref"
}

find_std_doc_root() {
  local book_dir="$1"
  if [[ -d "$book_dir/stdlib/doc/libs" ]]; then
    echo "stdlib/doc/libs"
    return 0
  fi
  if [[ -d "$book_dir/stdlib/doc" ]]; then
    echo "stdlib/doc"
    return 0
  fi
  local doc_src
  doc_src="$(find "$book_dir" -type f -name summary_cjnative.md -print -quit || true)"
  if [[ -n "$doc_src" ]]; then
    echo "$(dirname "${doc_src#${book_dir}/}")"
    return 0
  fi
  doc_src="$(find "$book_dir" -type f -name SUMMARY.md -print -quit || true)"
  if [[ -n "$doc_src" ]]; then
    echo "$(dirname "${doc_src#${book_dir}/}")"
    return 0
  fi
  return 1
}

find_stdx_doc_root() {
  local book_dir="$1"
  if [[ -d "$book_dir/doc" ]]; then
    echo "doc"
    return 0
  fi
  local doc_src
  doc_src="$(find "$book_dir" -type f -name summary_cjnative.md -print -quit || true)"
  if [[ -n "$doc_src" ]]; then
    echo "$(dirname "${doc_src#${book_dir}/}")"
    return 0
  fi
  doc_src="$(find "$book_dir" -type f -name SUMMARY.md -print -quit || true)"
  if [[ -n "$doc_src" ]]; then
    echo "$(dirname "${doc_src#${book_dir}/}")"
    return 0
  fi
  return 1
}

copy_assets() {
  local book_dir="$1"
  mkdir -p "$book_dir/theme" "$book_dir/scripts"
  cp -r "$DOCS_ROOT/theme/." "$book_dir/theme/"
  find "$DOCS_ROOT/scripts" -maxdepth 1 -type f -print0 | xargs -0 -I{} cp -f {} "$book_dir/scripts/"
  cp -f "$DOCS_ROOT/book.toml" "$book_dir/book.toml"
}

set_book_src() {
  local book_toml="$1"
  local src="$2"
  # Pass values as argv to Python and use a quoted heredoc so the embedded Python code
  # is not subject to shell interpolation. This avoids NameError for `src`.
  python3 - "$book_toml" "$src" <<'PY'
from pathlib import Path
import sys
book_toml = sys.argv[1]
src = sys.argv[2]
p = Path(book_toml)
text = p.read_text()
text = text.replace('src = "src"', f'src = "{src}"')
p.write_text(text)
PY
}

set_gitinfo_branch() {
  local book_toml="$1"
  local branch="${2#origin/}"
  python3 - "$book_toml" "$branch" <<'PY'
from pathlib import Path
import re
import sys

book_toml = sys.argv[1]
branch = sys.argv[2]
p = Path(book_toml)
text = p.read_text()
pattern = re.compile(r'(^\[preprocessor\.gitinfo\]\n)(.*?)(?=^\[|\Z)', re.M | re.S)
match = pattern.search(text)
if not match:
    raise SystemExit("[preprocessor.gitinfo] not found")

body = match.group(2)
line = f'branch = "{branch}"'
if re.search(r'^branch\s*=', body, re.M):
    body = re.sub(r'^branch\s*=.*$', line, body, count=1, flags=re.M)
else:
    body = body.rstrip() + "\n" + line + "\n"

text = text[:match.start(2)] + body + text[match.end(2):]
p.write_text(text)
PY
}

normalize_summary() {
  local doc_root="$1"
  if [[ -f "$doc_root/summary_cjnative.md" ]]; then
    cp -f "$doc_root/summary_cjnative.md" "$doc_root/SUMMARY.md"
  fi
}

prepare_std_book() {
  local repo="$1"
  local worktree_dir="$2"
  local ref="$3"
  local doc_root="${4:-}"
  local gitinfo_branch="${5:-$ref}"
  create_worktree "$repo" "$worktree_dir" "$ref"
  if [[ -z "$doc_root" ]]; then
    doc_root="$(find_std_doc_root "$worktree_dir" || true)"
  fi
  if [[ -z "$doc_root" ]]; then
    echo "stdlib doc not found in $worktree_dir" >&2
    exit 1
  fi
  rm -rf "$worktree_dir/$doc_root/std_en" || true
  rm -f "$worktree_dir/$doc_root/summary_cjnative_EN.md" || true
  normalize_summary "$worktree_dir/$doc_root"
  copy_assets "$worktree_dir"
  set_book_src "$worktree_dir/book.toml" "$doc_root"
  set_gitinfo_branch "$worktree_dir/book.toml" "$gitinfo_branch"
}

prepare_stdx_book() {
  local repo="$1"
  local worktree_dir="$2"
  local ref="$3"
  local doc_root="${4:-}"
  local gitinfo_branch="${5:-$ref}"
  create_worktree "$repo" "$worktree_dir" "$ref"
  if [[ -z "$doc_root" ]]; then
    doc_root="$(find_stdx_doc_root "$worktree_dir" || true)"
  fi
  if [[ -z "$doc_root" ]]; then
    echo "stdx doc not found in $worktree_dir" >&2
    exit 1
  fi
  rm -rf "$worktree_dir/$doc_root/libs_stdx_en" || true
  rm -f "$worktree_dir/$doc_root/summary_cjnative_EN.md" || true
  normalize_summary "$worktree_dir/$doc_root"
  copy_assets "$worktree_dir"
  set_book_src "$worktree_dir/book.toml" "$doc_root"
  set_gitinfo_branch "$worktree_dir/book.toml" "$gitinfo_branch"
}

build_book() {
  local book_dir="$1"
  local base_title="$2"
  local dest_dir="$3"
  local ts
  ts="$(TZ=Asia/Shanghai date +"%Y-%m-%d %H:%M")"
  (cd "$book_dir" && MDBOOK_BOOK__TITLE="$base_title $ts" mdbook build --dest-dir "$dest_dir")
  python3 "$DOCS_ROOT/scripts/export_docs_index.py" "$dest_dir" --book-dir "$book_dir"
  python3 "$DOCS_ROOT/scripts/validate_docs_index.py" "$dest_dir/docs-index.json"
  test -f "$dest_dir/index.html"
  test -f "$dest_dir/docs-index.json"
}

install_std_coverage_report() {
  local dest_dir="$1"
  local enabled="${ENABLE_STD_COVERAGE:-false}"
  if [[ "$enabled" != "true" ]]; then
    log "std coverage report disabled"
    return 0
  fi

  local work_dir="${RUNNER_TEMP:-/tmp}/std-coverage-report"
  local report_root="${STD_COVERAGE_REPORT_ROOT:-coverage_report_for_std_main}"
  local report_file="${STD_COVERAGE_REPORT_FILE:-coverage_report_for_std_main.tar.gz}"
  local archive="$work_dir/$report_file"
  local coverage_dir="$dest_dir/coverage"
  rm -rf "$work_dir"
  mkdir -p "$work_dir"

  log "downloading latest std coverage report: $report_root/$report_file"
  python3 "$DOCS_ROOT/scripts/download_std_coverage.py" \
    --outdir "$work_dir" \
    --overwrite \
    --allow-missing \
    --report-root "$report_root" \
    --report-file "$report_file"

  if [[ ! -f "$archive" ]]; then
    if [[ -f "$coverage_dir/html_output_total/index.html" ]]; then
      log "std coverage archive unavailable; keeping existing coverage report"
    else
      log "std coverage archive unavailable; publishing docs without coverage report"
    fi
    return 0
  fi

  rm -rf "$coverage_dir"
  mkdir -p "$coverage_dir"
  log "installing std coverage report into $coverage_dir"
  tar -xzf "$archive" -C "$coverage_dir" --strip-components=1 result
  test -f "$coverage_dir/html_output_total/index.html"
  write_redirect "$coverage_dir/index.html" "./html_output_total/index.html" "Cangjie Std Coverage"
}

write_redirect() {
  local out_file="$1"
  local target="$2"
  local title="${3:-Redirecting…}"
  mkdir -p "$(dirname "$out_file")"
  cat > "$out_file" <<EOF
<!DOCTYPE html>
<html lang="en">
  <head>
    <meta charset="UTF-8">
    <meta http-equiv="refresh" content="0; url=${target}">
    <script>location.replace("${target}");</script>
    <title>${title}</title>
  </head>
  <body>
    <a href="${target}">Go to docs</a>
  </body>
</html>
EOF
}
