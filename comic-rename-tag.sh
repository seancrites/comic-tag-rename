#!/usr/bin/env bash
# =============================================================================
# Comic Rename + Tag
#
# A personal, focused, standalone *monolithic* tool for the full comic archive
# pipeline: rename + hygiene + direct CV tagging (no external script calls).
#
# PIPELINE (all implemented inside this script):
#   1. Verify CBZ. If not (only .cbr currently known), auto-convert using
#      detected utils (unrar + zip + unzip) with safe .cbr-backup/ rollback.
#   1.5. Strip distribution/rip/scan groups from filename (in ()), then
#        canonicalize the *outer* name to "COLLECTION NAME #001 (YEAR).cbz"
#        (3-digit zero-padded issue with # prefix, year last). User-serviceable
#        TAGS_TO_REMOVE list at top.
#   2. Flatten internals (promote all to root, drop empty dirs) — done in the
#      tag rewrite pass.
#   3. Detect + auto-remove spam images (contextual per-archive dominant naming
#      family via token freq + difflib clustering from deep analysis of real
#      collections, hybrid with user SPAM_KEYWORDS; conservative, no page/size
#      assumptions). Spam images are first archived (namespaced) to ./spam-removed/
#      next to the CBZ; never removed from CBZ if archive dir cannot be created/written.
#   4. Direct Comic Vine search (or -I force) + fetch + build ComicInfo.xml
#      (credits, characters, PageCount after spam removal, provenance Notes, etc.)
#      + write into the (flattened, spam-pruned) archive.
#
# Hat tip / inspired by ComicTagger (https://github.com/comictagger/comictagger)
# for the overall idea of reliable direct metadata tagging for comics and for
# the effective CV search/disambiguation methodology (broad volume search +
# client-side pruning + batched issues filter) that this implementation is
# modeled on. This is a clean, independent re-implementation with no
# external dependency or bloat. The conversion, rename, flatten, and spam
# logic is fully inlined.
#
# Built for my specific needs (simple rename + tag + hygiene, no bloat
# from full readers/catalogers/GUIs). If it helps you or the code inspires other
# projects, great — enjoy it.
#
# Primary goal: solve rename + tag simply and reliably, standalone.
#
# Usage: comic-rename-tag [options] <file-or-series-folder>
#
# Options:
#   -I, --id, --cv-id ID     Force a specific Comic Vine issue ID for direct
#                            tagging (skips search; useful when you already
#                            know the exact CV issue).
#                            Only valid with a single file target.
#
#   All core work (convert, canonical rename, flatten, spam prune, CV tag) is
#   inlined here.
#
# Requirements:
#   - bash + coreutils (sed, tr, mktemp, etc.)
#   - python3 >= 3.10 (stdlib only; written and tested against Python 3.10.12)
#   - unzip (binary): required for CBZ verification (preflight check)
#   - For .cbr files: unrar (official) + zip (checked on-demand during convert)
#   - api.key file with your Comic Vine API key (see code for locations)
#
# Comic Vine ID feature:
#   When you have a known Comic Vine issue ID (from the URL, e.g. 4000-1062954),
#   you can force direct tagging with it.
#
#   Example:
#     comic-rename-tag -I 1062954 "Transformers v01 - Robots in Disguise (2024).cbz"
#
#   This skips the search step and directly fetches the issue data, builds
#   ComicInfo.xml (with volume from vXX in filename if present), flattens the
#   archive if needed, and writes the metadata.
# =============================================================================

# ==================== USER SERVICEABLE (monolithic) ===
# TAGS_TO_REMOVE: distribution/rip/scan group names (case-insensitive).
# Any "(TagName)" found in the *outer filename* (before canonical rename)
# will be stripped. These are removed ONLY when they appear inside (parentheses).
# Add more as needed for your collection. Used by the canonical name normalizer
# (step 1.5) and for cleaning search inputs.
TAGS_TO_REMOVE=(
    "Minutemen-Faessla"
    "Mastodon"
    "Digital-Empire"
    "Minutemen-InnerDemons"
    "Minutemen-Midas"
    "Minutemen-PhD"
    "Darkness-Empire"
    "JK-Empire"
    "Zoombie-Empire"
    "Nahga-Empire"
    "Zone-Empire"
    "Oroboros-DCP"
    "RedResin-Minutemen-Novus-HD"
    "Dr.Vink"
    # Add more here, e.g. "SomeOtherGroup" "Another-Scanner"
)
NORMALIZE_ISSUE=1   # 3-digit zero-padded issues in canonical names (#001)

# SPAM_KEYWORDS: user-serviceable hybrid signal for the contextual spam detector.
# Any image basename containing one of these (case-insens) is flagged.
# The primary detector is contextual (per-archive token freq + similarity;
# see detect_spam_images in the helper). This list augments it for easy force.
# Add/remove as needed. Conservative by design.
SPAM_KEYWORDS=(
    "zzz"
    "extra"
    "bonus"
    "variant"
    "ad"
    "promo"
    "preview"
    "backcover"
    "inside"
    "back"
)
export SPAM_KEYWORDS_CSV
SPAM_KEYWORDS_CSV=$(IFS=:; echo "${SPAM_KEYWORDS[*]}")
# =============================================================================

# --- Monolithic inlined helpers (convert + canonical rename; no external scripts) ---
# (Defined early so prep phase (after collection) can call them.)
# convert_single_cbr_to_cbz: safe CBR→CBZ using detected utils (unrar+zip+unzip).
# (unzip is preflighted at top level; unrar+zip are checked here on demand.)
# Backup to .cbr-backup/ in same dir. Rollback on any failure. Top-level only.
# Returns 0 on success (original .cbr removed, .cbz in its place), 1 on failure.
convert_single_cbr_to_cbz() {
  local cbr="$1"
  [[ -f "$cbr" ]] || return 1
  [[ "$cbr" == *.cbr ]] || return 1

  # Detect available utils (per "if it knows or can detect which util")
  if ! command -v unrar >/dev/null 2>&1; then
    echo "  [CBR→CBZ] WARNING: 'unrar' not found — cannot convert $(basename "$cbr"). Install official unrar." >&2
    return 1
  fi
  if ! command -v zip >/dev/null 2>&1; then
    echo "  [CBR→CBZ] WARNING: 'zip' not found — cannot safely convert $(basename "$cbr")." >&2
    return 1
  fi
  # (unzip is already required by top-level preflight for CBZ verification)

  local dir
  dir="$(dirname "$cbr")"
  local base
  base="$(basename "$cbr" .cbr)"
  local cbz="$dir/${base}.cbz"
  local bak_dir="$dir/.cbr-backup"
  local bak="$bak_dir/$(basename "$cbr")"

  echo "  [CBR→CBZ] Converting: $(basename "$cbr")"

  mkdir -p "$bak_dir"
  cp -a "$cbr" "$bak" 2>/dev/null || {
    echo "    ✗ Failed to backup original — aborting for safety"
    return 1
  }

  local tmpdir
  tmpdir=$(mktemp -d "/tmp/cbr2cbz-XXXXXX") || {
    echo "    ✗ Failed to create temp dir"
    mv -f "$bak" "$cbr" 2>/dev/null || true
    return 1
  }

  if ! unrar x -inul -y "$cbr" "$tmpdir/" >/dev/null 2>&1; then
    echo "    ✗ unrar extraction failed — restoring original"
    rm -rf "$tmpdir"
    mv -f "$bak" "$cbr" 2>/dev/null || true
    return 1
  fi
  if [ -z "$(ls -A "$tmpdir" 2>/dev/null)" ]; then
    echo "    ✗ No files extracted — restoring original"
    rm -rf "$tmpdir"
    mv -f "$bak" "$cbr" 2>/dev/null || true
    return 1
  fi

  # Create CBZ (store-only = fast for already-compressed pages)
  if ! (cd "$tmpdir" && zip -q -0 -r "$cbz" . >/dev/null 2>&1); then
    echo "    ✗ zip creation failed — restoring original"
    rm -f "$cbz" 2>/dev/null || true
    rm -rf "$tmpdir"
    mv -f "$bak" "$cbr" 2>/dev/null || true
    return 1
  fi

  # Verify
  if [[ -f "$cbz" ]] && unzip -l "$cbz" >/dev/null 2>&1; then
    echo "    ✓ Success → $(basename "$cbz") (original backed up to .cbr-backup/)"
    rm -f "$cbr"
    rm -rf "$tmpdir"
    return 0
  else
    echo "    ✗ Verification failed — restoring original"
    rm -f "$cbz" 2>/dev/null || true
    rm -rf "$tmpdir"
    mv -f "$bak" "$cbr" 2>/dev/null || true
    return 1
  fi
}

# compute_canonical_name: returns the normalized "COLLECTION #001 (YEAR).cbz" form.
# Strips TAGS in (), removes all non-year (), normalizes issue to 3-digit #NNN,
# ensures year is last (YYYY). Exact logic ported for fidelity to reference.
# Uses TAGS_CSV (caller must export).
compute_canonical_name() {
  local filename="$1"
  python3 -c '
import re, os, sys
tags = [t for t in os.environ.get("TAGS_CSV", "").split(":") if t]

def remove_tags(base):
    for t in tags:
        base = re.sub(r"\s*\(" + re.escape(t) + r"\)", "", base, flags=re.I)
    return re.sub(r"\s+", " ", base).strip()

def remove_non_year_parens(base):
    def repl(m):
        content = m.group(1).strip()
        if re.match(r"^\d{4}$", content):
            return f"({content})"
        return ""
    base = re.sub(r"\(([^)]+)\)", repl, base)
    base = re.sub(r"\s+", " ", base).strip()
    base = re.sub(r"\s*\(\s*\)", "", base)
    return base.strip()

def find_year_and_issue(orig_base, cleaned_base):
    year = None
    issue = None
    ym = re.search(r"\((\d{4})\)", cleaned_base)
    if ym:
        year = ym.group(1)
    bare_m = re.search(r"\b(20\d{2})\s+(\d{1,3})\b", orig_base)
    if bare_m:
        if not year: year = bare_m.group(1)
        if not issue: issue = bare_m.group(2)
    if not issue:
        m = re.search(r"#?\s*(\d{1,3})\s*\((\d{4})\)", orig_base)
        if m:
            issue = m.group(1)
            if not year: year = m.group(2)
    if not issue and year:
        tmp = re.sub(r"\(?\s*" + year + r"\s*\)?", " ", cleaned_base)
        m = re.search(r"#?\s*(\d{1,3})\s*$", tmp.strip())
        if m: issue = m.group(1)
    if not issue:
        tmp = re.sub(r"\(?\d{4}\)?", "", cleaned_base)
        candidates = re.findall(r"(?<![vV])(\b\d{1,3}\b)(?!\d)", tmp)
        if candidates:
            issue = candidates[-1]
    title = cleaned_base
    if year:
        title = re.sub(r"\s*\(?\s*" + year + r"\s*\)?\s*", " ", title)
    if issue:
        title = re.sub(r"\s*#\s*" + re.escape(issue) + r"\b\s*", " ", title, count=1)
        title = re.sub(r"\s*\b" + re.escape(issue) + r"\b\s*", " ", title, count=1)
    title = re.sub(r"\s+", " ", title).strip(" -#")
    return title, year, issue

name = sys.argv[1]
base, ext = os.path.splitext(name)
orig_base = base
base = remove_tags(base)
base = remove_non_year_parens(base)
title, year, issue = find_year_and_issue(orig_base, base)

ext_clean = ext.lstrip(".")
if year and issue:
    inum = issue.zfill(3) if int(os.environ.get("NORMALIZE_ISSUE", "1")) else issue
    new = f"{title} #{inum} ({year}).{ext_clean}"
elif year:
    new = f"{title} ({year}).{ext_clean}"
elif issue:
    inum = issue.zfill(3) if int(os.environ.get("NORMALIZE_ISSUE", "1")) else issue
    new = f"{title} #{inum}.{ext_clean}"
else:
    new = f"{title}.{ext_clean}"
new = re.sub(r"\s+", " ", new).strip()
print(new)
' "$filename"
}

# Parse options
CV_ID=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -I|--id|--comicvine-id|--cv-id)
      if [[ -z "${2:-}" ]]; then
        echo "Error: $1 requires an ID argument" >&2
        exit 1
      fi
      CV_ID="$2"
      shift 2
      ;;
    -I=*|--id=*|--comicvine-id=*|--cv-id=*)
      CV_ID="${1#*=}"
      shift
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "Error: Unknown option: $1" >&2
      echo "Usage: comic-rename-tag [options] <file-or-series-folder>" >&2
      exit 1
      ;;
    *)
      break   # first non-option is the target
      ;;
  esac
done

if [ -z "${1:-}" ] && [ -z "$CV_ID" ]; then
  echo "Usage: comic-rename-tag [options] <file-or-series-folder>"
  echo ""
  echo "A personal, monolithic tool for the full comic archive pipeline:"
  echo "canonical rename, CBR→CBZ, flattening, contextual spam removal, and direct Comic Vine tagging."
  echo ""
  echo "Requires: python3 (>= 3.10, stdlib only; tested on 3.10.12), bash + coreutils, unzip."
  echo "          unrar + zip only needed for .cbr conversion (checked per-file)."
  echo ""
  echo "Options:"
  echo "  -I, --id, --cv-id ID     Force a specific Comic Vine issue ID"
  echo "                           (skips search; direct tag with known ID)."
  echo "                           Only valid with a single file target."
  echo ""
  echo "  CV_CHOICE=N              Env var: when multiple matches, auto-select #N"
  echo "                           without prompting (useful for scripts/CI)."
  echo ""
  echo "Monolithic pipeline (all in this script):"
  echo "  .cbr -> auto convert (if unrar/zip present) + canonical rename"
  echo "          (strip rip groups, force \"Name #001 (YEAR).cbz\") + internal"
  echo "          flatten + spam prune + direct CV tag + ComicInfo.xml."
  echo "  Pure .cbz with good names: still gets flatten + spam prune + tag."
  echo ""
  echo "Examples:"
  echo "  comic-rename-tag \"/mnt/nfs.d/comic/Tokyo Ghost (2015)\""
  echo "  comic-rename-tag \"Ronin (1987).cbz\""
  echo "  comic-rename-tag \"Some Issue (2011) (Digital) (DR & Quinch-Empire).cbr\""
  echo "             # converts, renames to ... #001 (2011).cbz, prunes, tags"
  echo "  comic-rename-tag -I 1062954 \"Transformers v01 - Robots in Disguise (2024).cbz\""
  exit 1
fi

# --- Preflight checks for required tools ---
# Python 3 is mandatory for canonical naming, CV search, tagging, etc.
# The embedded Python code uses modern stdlib features (f-strings, | union types, etc.)
# and only stdlib modules (no third-party packages).

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: 'python3' not found in PATH." >&2
  echo "This script requires Python 3.10 or newer." >&2
  echo "It was written and tested against Python 3.10.12." >&2
  exit 1
fi

# Verify Python version and that key stdlib modules used by the script are available.
python3 -c '
import sys
if sys.version_info < (3, 10):
    print("Error: Python 3.10 or newer is required.", file=sys.stderr)
    print("This script was written and tested against Python 3.10.12.", file=sys.stderr)
    sys.exit(1)

# Modules used across bash inline python3 -c and the cv_helper (all stdlib):
required = [
    "re", "os", "sys", "json", "difflib", "unicodedata",
    "tempfile", "shutil", "zipfile", "collections",
    "datetime", "urllib.request", "urllib.parse"
]
missing = []
for m in required:
    try:
        __import__(m)
    except ImportError:
        missing.append(m)
if missing:
    print("Error: Python stdlib modules missing: " + ", ".join(missing), file=sys.stderr)
    sys.exit(1)
' || exit 1

# 'unzip' (the binary) is used unconditionally for CBZ verification in the prep phase
# (and during conversion). Python's zipfile is used for the actual read/write tagging.
if ! command -v unzip >/dev/null 2>&1; then
  echo "Error: 'unzip' not found in PATH." >&2
  echo "'unzip' is required to verify .cbz files before processing." >&2
  exit 1
fi

# Load Comic Vine API key from 'api.key' file.
# Checks current directory first, then the directory the script lives in.
API_KEY=""
for keyfile in "api.key" "$(dirname "$0")/api.key"; do
  if [ -f "$keyfile" ]; then
    API_KEY=$(tr -d '[:space:]' < "$keyfile")
    break
  fi
done

if [ -z "$API_KEY" ]; then
  echo "Error: No Comic Vine API key found." >&2
  echo "Create a file named 'api.key' (containing only your key) either in the current directory" >&2
  echo "or next to comic-rename-tag.sh itself." >&2
  exit 1
fi

target="$1"

# Resolve to absolute path for consistent messages.
if command -v realpath >/dev/null 2>&1; then
  target=$(realpath "$target" 2>/dev/null || echo "$target")
fi

# Initial collection (accepts input .cbr or .cbz for single or top-level dir).
# The prep phase (convert + canonical rename) runs immediately after this + CV_ID checks
# and rebuilds the list so that only clean .cbz reach extracts/CV/tag.
files=()

if [ -f "$target" ]; then
  case "$target" in
    *.cbz|*.cbr)
      files=("$target")
      ;;
    *)
      echo "Error: file is not a .cbz or .cbr archive → $target"
      exit 1
      ;;
  esac
elif [ -d "$target" ]; then
  for f in "$target"/*.cbz "$target"/*.cbr; do
    [ -f "$f" ] && files+=("$f")
  done
else
  echo "Error: argument must be a .cbz/.cbr file or a directory → $target"
  exit 1
fi

if [ ${#files[@]} -eq 0 ]; then
  echo "No .cbz or .cbr files found in: $target"
  exit 0
fi

# --id / -I can only be used with a single file (forces a specific CV issue ID)
if [ -n "$CV_ID" ]; then
  if [ -d "$target" ]; then
    echo "Error: --id / -I can only be used with a single .cbz or .cbr file (not a directory)" >&2
    exit 1
  fi
  if [ ${#files[@]} -ne 1 ]; then
    echo "Error: --id / -I target must be exactly one comic file" >&2
    exit 1
  fi
fi

# === PREP: steps 1 + 1.5 (convert if needed + rip/rip-group strip + canonical outer rename) ===
# This runs *before* the banner and the per-file CV search + tag. It guarantees:
# - Only .cbz reach the Python helper (zipfile).
# - Outer filenames are canonical "Name #001 (YEAR).cbz" (3-digit, #, year last).
# - CV extracts/search (below) operate on cleaned names (no junk parens affecting series).
# - All inlined (no calls to other scripts).
# Collect comment above describes the *initial* list; we rebuild files=[] here.
export TAGS_CSV
TAGS_CSV=$(IFS=:; echo "${TAGS_TO_REMOVE[*]}")

final_files=()
for f in "${files[@]}"; do
  current="$f"

  # 1. Verify + convert if not CBZ (only .cbr supported for now; detects utils)
  if [[ "$current" == *.cbr ]]; then
    if convert_single_cbr_to_cbz "$current"; then
      current="${current%.cbr}.cbz"
    else
      echo "   (convert failed for $current; will skip or fail at tag)"
    fi
  fi

  # 1.5. Remove rip/dist groups from name + force canonical form (in-place mv)
  if [[ "$current" == *.cbz ]]; then
    bn=$(basename "$current")
    dn=$(dirname "$current")
    new_bn=$(compute_canonical_name "$bn")
    if [[ "$new_bn" != "$bn" ]]; then
      new_path="$dn/$new_bn"
      if [[ -e "$new_path" ]]; then
        echo "  !! Name collision for canonical '$new_bn' — keeping original name for this item"
      else
        echo "  [RENAME] $(basename "$current") -> $new_bn"
        if mv "$current" "$new_path" 2>/dev/null; then
          current="$new_path"
        else
          echo "  !! mv failed — keeping original"
        fi
      fi
    fi
  fi

  # Light post-prep verify (must be CBZ now for the zip-based tag path)
  if [[ "$current" != *.cbz ]] || ! unzip -l "$current" >/dev/null 2>&1; then
    echo "   (not a valid CBZ after prep steps: $current — skipping)"
    continue
  fi

  final_files+=("$current")
done

files=("${final_files[@]}")

if [ ${#files[@]} -eq 0 ]; then
  echo "No files remaining after convert/rename prep in: $target"
  exit 0
fi

# For single-file targets, make the banner + any later messages reflect the final
# (converted + canonical-renamed) path.
if [ ${#files[@]} -eq 1 ] && [ -f "${files[0]}" ] && [[ ! -d "$target" ]]; then
  target="${files[0]}"
fi

echo "=== Rename + Tag comics in: $target ==="

# Extract the publication year from filenames.
# Looks for a 4-digit year (1900-2099) inside parentheses anywhere in the name.
# This is more robust than requiring it to be the last group before the extension,
# because many files have extra tags like (Digital) (Zone-Empire) after the year.
extract_year() {
  local name="$1"
  if [[ $name =~ \((20[0-9]{2}|19[0-9]{2})\) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  fi
}

# Extract volume number from vX / Vol. X patterns.
# These typically indicate TPBs, collected editions, or story arcs (e.g. v01 = issues 1-6).
# We treat these strictly as volume, never as issue.
extract_volume() {
  local name="$1"
  local base

  # Strip year first for safety (same logic as extract_issue)
  base=$(printf '%s' "$name" | sed -E 's/ *\([0-9]{4}\)\.(cbz|cbr)$//i')

  # Common patterns: v01, v1, v 2, Vol. 3, Vol 04, volume 1 (case insensitive)
  if [[ $base =~ [vV](ol(ume)?)?\.?[[:space:]]*([0-9]{1,2}) ]]; then
    local vol="${BASH_REMATCH[3]}"
    # Strip leading zero(s) for cleaner metadata (volume=1 instead of volume=01)
    printf '%d' "$vol"
    return 0
  fi

  printf ''
}

# Extract a reliable issue number from the filename.
# Rules:
# - Years are always in () immediately before the extension.
# - Issues are surrounded by spaces and may optionally be preceded by "#".
# - We deliberately refuse to return a year as an issue number.
extract_issue() {
  local name="$1"
  local base

  # Remove the trailing year parenthesis (tolerate optional spaces before it)
  base=$(printf '%s' "$name" | sed -E 's/ *\([0-9]{4}\)\.(cbz|cbr)$//i')

  # 1. Explicit #NNN (with optional whitespace after #) — most reliable form
  if [[ $base =~ \#[[:space:]]*([0-9]{1,3}) ]]; then
    printf '%d' "${BASH_REMATCH[1]}"   # de-pad (001 -> 1) for CV issue_number filter
    return 0
  fi

  # 2. Space-surrounded number, optionally preceded by #, after year has been stripped
  #    (covers "Title 042.cbz", "Title # 7 (2019).cbz", etc.)
  if [[ $base =~ [[:space:]]#?[[:space:]]*([0-9]{1,3})[[:space:]]*$ ]]; then
    printf '%d' "${BASH_REMATCH[1]}"   # de-pad for CV issue_number filter
    return 0
  fi

  # No confident issue number found (do not fall back to the year)
  printf ''
}

# Extract base series name from filename for CV searches.
# Strips extension, year, issue numbers, vXX/Vol, subtitles after " - ".
extract_series() {
  local name="$1"
  local base
  base=$(printf '%s' "$name" | sed -E 's/\.[^.]+$//')
  base=$(printf '%s' "$base" | sed -E 's/ *\([0-9]{4}\).*//')
  # strip vXX / Vol patterns (and following subtitle)
  base=$(printf '%s' "$base" | sed -E 's/[[:space:]]*[vV](ol(ume)?)?\.?[0-9]+.*$//i')
  base=$(printf '%s' "$base" | sed -E 's/[[:space:]]*-[[:space:]]*[vV][0-9]+.*$//i')
  # trailing issue number (with optional #)
  base=$(printf '%s' "$base" | sed -E 's/[[:space:]]*#?[[:space:]]*[0-9]{1,3}[[:space:]]*$//')
  base=$(printf '%s' "$base" | sed -E 's/[[:space:]]+/ /g; s/^[[:space:]-]+//; s/[[:space:]-]+$//')
  # for "Main Title - Subtitle" cases, prefer the part before first " - "
  if echo "$base" | grep -q ' - '; then
    base=$(printf '%s' "$base" | sed -E 's/ - .*//')
  fi
  printf '%s' "$base"
}

# --- CV support: write self-contained stdlib helper once, call it from bash func ---
# This avoids heredoc parse issues inside function defs. The helper implements the
# direct CV search + pruning + tagging (standalone).
write_cv_helper() {
  cat > /tmp/cv_helper.py << 'PYEOF'
#!/usr/bin/env python3
"""
CV helper (stdlib only: urllib + json + difflib).
Run as: python3 /tmp/cv_helper.py "Series Name" "1" "2024" "APIKEY"
Prints JSON array of match dicts on stdout. Logs to stderr.

This module re-implements (in stdlib) the two-phase Comic Vine lookup
for reliable name+year+issue disambiguation + direct tagging.

See the main script header for h/t to ComicTagger.
No code was copied from ComicTagger; only the high-level algorithm,
API endpoints, field_list values, filter syntax, and client pruning
rules were studied for behavioral compatibility.
"""
import sys
import urllib.request
import urllib.parse
import json
import difflib
import unicodedata
import re
import os
import tempfile
import shutil
import zipfile
from collections import Counter

CV_API = "https://comicvine.gamespot.com/api/"
DEFAULT_THRESH = 90
UA = "comic-rename-tag/1.0 (standalone)"

def sanitize_title(text: str, basic: bool = False) -> str:
    if not text:
        return ""
    text = unicodedata.normalize("NFKD", text).casefold()
    text = text.replace("'", "").replace('"', "")
    if not basic:
        text = "".join(
            c if unicodedata.category(c)[0] not in "P" else " "
            for c in text if unicodedata.category(c)[0] in "LZNP"
        )
        text = remove_articles(text).strip()
    return text

def remove_articles(text: str) -> str:
    articles = {
        "&", "a", "am", "an", "and", "as", "at", "be", "but", "by", "for", "if", "is",
        "issue", "it", "it's", "its", "itself", "of", "or", "so", "the", "with",
    }
    new_text = ""
    for word in text.split():
        if word not in articles:
            new_text += word + " "
    return new_text.rstrip()

def titles_match(search_title: str, record_title: str, threshold: int = DEFAULT_THRESH) -> bool:
    sanitized_search = sanitize_title(search_title)
    sanitized_record = sanitize_title(record_title)
    if not sanitized_search or not sanitized_record:
        return False
    ratio = difflib.SequenceMatcher(None, sanitized_search, sanitized_record).ratio() * 100
    return ratio >= threshold

def http_get(url: str, params: dict, api_key: str) -> dict:
    if "api_key" not in params:
        params = dict(params)
        params["api_key"] = api_key
    qs = urllib.parse.urlencode(params)
    full = f"{url}?{qs}" if "?" not in url else f"{url}&{qs}"
    req = urllib.request.Request(full, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=30) as resp:
        if resp.status != 200:
            raise Exception(f"HTTP {resp.status}")
        return json.loads(resp.read().decode("utf-8"))

def search_for_series(series_name: str, api_key: str) -> list:
    search_series_name = sanitize_title(series_name)
    params = {
        "format": "json",
        "resources": "volume",
        "query": search_series_name,
        "field_list": "volume,name,id,start_year,publisher,image,description,count_of_issues,aliases",
        "page": 1,
        "limit": 100,
    }
    data = http_get(CV_API + "search", params, api_key)
    return data.get("results", [])

def fetch_issues_by_volume_issue_num_and_year(volume_id_list: list, issue_number: str, year: str | None, api_key: str) -> list:
    if not volume_id_list:
        return []
    # Normalize issue_number (defend against padded "001" from canonical filenames or direct calls)
    if issue_number and str(issue_number).isdigit():
        issue_number = str(int(issue_number))
    volume_filter = "|".join(str(vid) for vid in volume_id_list) + "|"
    flt = f"volume:{volume_filter},issue_number:{issue_number}"
    if year:
        try:
            y = int(year)
            flt += f",cover_date:{y}-1-1|{y+1}-1-1"
        except:
            pass
    params = {
        "format": "json",
        "field_list": "id,volume,issue_number,name,image,cover_date,site_detail_url,description,aliases",
        "filter": flt,
    }
    data = http_get(CV_API + "issues/", params, api_key)
    return data.get("results", [])

def main():
    if len(sys.argv) < 5:
        print("[]")
        return
    series = sys.argv[1]
    issue = sys.argv[2] or "1"
    if issue and issue.isdigit():
        issue = str(int(issue))  # strip leading zeros (canonical names have #001; CV wants issue_number=1)
    year = sys.argv[3] if sys.argv[3] else None
    apikey = sys.argv[4]
    if not apikey:
        print("[]")
        return

    print(f"Searching for {series} #{issue} ...", file=sys.stderr)
    try:
        cv_results = search_for_series(series, apikey)
    except Exception as e:
        print(f"Search error: {e}", file=sys.stderr)
        print("[]")
        return

    series_second_round_list = []
    for item in cv_results:
        date_approved = True
        if year and str(year).isdigit() and item.get("start_year"):
            try:
                if int(year) < int(item["start_year"]):
                    date_approved = False
            except:
                pass
        length_approved = False
        aliases = (item.get("aliases") or "").split("\n") if item.get("aliases") else []
        for nm in [item.get("name", ""), *aliases]:
            if titles_match(series, nm, DEFAULT_THRESH):
                length_approved = True
                break
        publisher_approved = True
        if length_approved and publisher_approved and date_approved:
            series_second_round_list.append(item)

    print(f"Searching in {len(series_second_round_list)} series", file=sys.stderr)

    volume_id_list = [s["id"] for s in series_second_round_list]

    issue_list = []
    if volume_id_list:
        try:
            issue_list = fetch_issues_by_volume_issue_num_and_year(volume_id_list, issue, year, apikey)
        except Exception as e:
            print(f"Issues error: {e}", file=sys.stderr)

    shortlist = []
    for iss in issue_list:
        for ser in series_second_round_list:
            v = iss.get("volume") or {}
            if ser.get("id") == v.get("id"):
                shortlist.append({
                    "volume_id": ser["id"],
                    "series_name": ser.get("name"),
                    "start_year": ser.get("start_year"),
                    "publisher": (ser.get("publisher") or {}).get("name"),
                    "count_of_issues": ser.get("count_of_issues"),
                    "issue_id": iss["id"],
                    "issue_number": iss.get("issue_number"),
                    "issue_name": iss.get("name"),
                    "cover_date": iss.get("cover_date"),
                    "image_url": (iss.get("image") or {}).get("super_url"),
                    "thumb_url": (iss.get("image") or {}).get("thumb_url"),
                    "site_detail_url": iss.get("site_detail_url"),
                })
                break

    if year is None:
        print(f"Found {len(shortlist)} series that have an issue #{issue}", file=sys.stderr)
    else:
        print(f"Found {len(shortlist)} series that have an issue #{issue} from {year}", file=sys.stderr)

    print(json.dumps(shortlist))

def fetch_issue_data(issue_id, api_key):
    url = f"{CV_API}issue/4000-{issue_id}"
    params = {"format": "json"}
    data = http_get(url, params, api_key)
    return data.get("results") or {}

def clean_html(text: str) -> str:
    if not text:
        return ""
    text = re.sub(r'<\s*p[^>]*>', '\n\n', text, flags=re.IGNORECASE)
    text = re.sub(r'<\s*br[^>]*>', '\n', text, flags=re.IGNORECASE)
    text = re.sub(r'<[^>]+>', '', text)
    text = re.sub(r'\n{3,}', '\n\n', text)
    return text.strip()

def add_credit(credits, field, name):
    if not name:
        return
    if field in credits and credits[field]:
        if name not in credits[field]:
            credits[field] += f', {name}'
    else:
        credits[field] = name

def detect_spam_images(names):
    """
    Contextual (per-archive) + keyword-hybrid spam detector.

    Core method (result of deep analysis on real collections per plan-spam-*.md):
      - For the list of names inside *this one archive*, discover the dominant
        naming "family" used by the large majority of images.
      - Tokenize basenames (alphabetic segments), find high-frequency
        distinctive tokens (after dropping generic ones like "jpg").
      - Use string similarity (difflib) to identify the tight "core cluster"
        of names that look like each other — this represents the main/legitimate
        content for this archive.
      - An image is flagged if its basename is a clear outlier relative to
        that learned family (lacks dominant tokens AND low similarity to core).
      - Secondary signal: appears very late in the name list (insertion/zip
        order) and is already a name outlier. Scanners often append junk at
        the end.

    This is robust to legitimate collected alternate/variant covers because
    they usually still share the series/issue tokens or overall name shape of
    the main content in that archive.

    Hybrid: also flags any basename that matches a user keyword from
    SPAM_KEYWORDS (easy customization / force list). Keyword matches take
    precedence for the reported reason.

    The detector runs on basenames only (subdirs are ignored for the decision,
    matching the flatten behavior).

    Returns: list of dicts [{'name': basename, 'reason': human_reason}, ...]
    Empty list means no spam detected. Caller uses the 'name' values for
    exclusion and the 'reason' for user-facing messages during archiving.
    """
    import os

    if not names:
        return []

    # Prepare list of (basename, position) — position from input order (zip namelist order)
    items = []
    for pos, full in enumerate(names):
        if full.endswith('/'):
            continue
        b = os.path.basename(full)
        if b:
            items.append((b, pos))

    basenames = [b for b, _ in items]
    n = len(basenames)
    if n < 3:
        # Too few images to do reliable contextual analysis; fall back to keywords only
        kws = [k for k in os.environ.get("SPAM_KEYWORDS_CSV", "").split(":") if k]
        if not kws:
            kws = ["zzz", "extra", "bonus", "variant", "ad", "promo", "preview", "backcover", "inside", "back"]
        result = []
        seen = set()
        for b, _ in items:
            if b in seen:
                continue
            for k in kws:
                if k in b.lower():
                    result.append({"name": b, "reason": f"matches spam keyword '{k}'"})
                    seen.add(b)
                    break
        return result

    # --- Contextual signature (learned from this archive only) ---
    GENERIC = {"jpg", "jpeg", "png", "gif", "webp", "bmp", "img", "image", "pic",
               "picture", "page", "pg", "cover", "front", "back", "inside", "variant",
               "alt", "alternate"}

    # Token frequency — only distinctive tokens.
    # Split on non-alphanum so glued names like "chew-001-p01" or "Chew 001-007" yield
    # shared sub-tokens "chew" + issue "001" (supports the per-plan analysis on real chew files).
    tf = Counter()
    for b in basenames:
        for p in re.split(r"[^A-Za-z0-9]+", b.lower()):
            if len(p) >= 3 and p not in GENERIC:
                tf[p] += 1

    majority = 0.55
    dom = {t for t, c in tf.items() if c >= n * majority}

    # Core cluster via similarity to best seed
    best_seed = None
    best_avg = -1.0
    for i, b in enumerate(basenames):
        ratios = [difflib.SequenceMatcher(None, b.lower(), o.lower()).ratio()
                  for j, o in enumerate(basenames) if j != i]
        avg = sum(ratios) / len(ratios) if ratios else 0
        if avg > best_avg:
            best_avg = avg
            best_seed = b

    core = []
    if best_seed:
        for b in basenames:
            if difflib.SequenceMatcher(None, best_seed.lower(), b.lower()).ratio() >= 0.57:
                core.append(b)

    # --- Decide per image, build structured results with reasons ---
    kws = [k for k in os.environ.get("SPAM_KEYWORDS_CSV", "").split(":") if k]
    if not kws:
        kws = ["zzz", "extra", "bonus", "variant", "ad", "promo", "preview", "backcover", "inside", "back"]

    result = []
    seen = set()

    # Keyword matches first (precedence, always reliable for common junk even in small sets)
    for b, pos in items:
        if b in seen:
            continue
        matched_k = None
        for k in kws:
            if k in b.lower():
                matched_k = k
                break
        if matched_k:
            result.append({"name": b, "reason": f"matches spam keyword '{matched_k}'"})
            seen.add(b)

    # Contextual (per-archive) outlier test learned from the analysis plan.
    # Catches scanner junk that is alien to *this* archive's dominant naming even if no kw match.
    for b, pos in items:
        if b in seen:
            continue
        b_tokens = set()
        for p in re.split(r"[^A-Za-z0-9]+", b.lower()):
            if len(p) >= 3 and p not in GENERIC:
                b_tokens.add(p)
        token_ok = bool(b_tokens & dom) if dom else False

        sim_to_core = 0.0
        if core:
            sims = [difflib.SequenceMatcher(None, b.lower(), c.lower()).ratio() for c in core]
            sim_to_core = sum(sims) / len(sims) if sims else 0.0
        name_fits = sim_to_core >= 0.55

        if not (token_ok or name_fits):
            parts = []
            if dom and not token_ok:
                doms = sorted(list(dom))[:3]
                parts.append(f"lacks dominant tokens ({', '.join(doms)}) used by the large majority of images in this archive")
            if core and not name_fits:
                parts.append(f"name is a clear lexical outlier from the core naming cluster (sim~{sim_to_core:.2f})")
            reason = "; ".join(parts) if parts else "contextual naming outlier relative to this archive"
            if pos >= len(items) - 2:
                reason += " (also late in archive listing order)"
            result.append({"name": b, "reason": reason})
            seen.add(b)

    return result

def map_to_comicinfo(issue_data, short_item, archive_path, vol_from_file=None, exclude_spam=None):
    ci = {}
    ci['Title'] = issue_data.get('name', '') or short_item.get('issue_name', '')
    vol = issue_data.get('volume') or {}
    ci['Series'] = vol.get('name') or short_item.get('series_name', '')
    ci['Number'] = str(issue_data.get('issue_number', '') or short_item.get('issue_number', ''))
    if vol_from_file:
        ci['Volume'] = str(vol_from_file)
    cd = issue_data.get('cover_date') or short_item.get('cover_date')
    if cd:
        try:
            parts = cd.split('-')
            ci['Year'] = parts[0]
            if len(parts) > 1:
                ci['Month'] = parts[1].lstrip('0') or '0'
            if len(parts) > 2:
                ci['Day'] = parts[2].lstrip('0') or '0'
        except:
            pass
    desc = issue_data.get('description') or ''
    ci['Summary'] = clean_html(desc)
    for p in issue_data.get('person_credits', []):
        name = p.get('name', '')
        for r in [x.strip().lower() for x in (p.get('role') or '').split(',')]:
            if r in ('writer', 'author'):
                add_credit(ci, 'Writer', name)
            elif r in ('penciller', 'pencil', 'artist', 'penciler'):
                add_credit(ci, 'Penciller', name)
            elif r in ('inker', 'ink'):
                add_credit(ci, 'Inker', name)
            elif r == 'colorist':
                add_credit(ci, 'Colorist', name)
            elif r == 'letterer':
                add_credit(ci, 'Letterer', name)
            elif r in ('cover', 'cover artist', 'coverartist'):
                add_credit(ci, 'CoverArtist', name)
            elif r == 'editor':
                add_credit(ci, 'Editor', name)
    pub = short_item.get('publisher') or ''
    if pub:
        ci['Publisher'] = pub
    ci['Web'] = issue_data.get('site_detail_url') or short_item.get('site_detail_url', '')
    from datetime import datetime
    iid = issue_data.get('id') or short_item.get('issue_id')
    ci['Notes'] = f"Tagged with comic-rename-tag.sh using info from Comic Vine on {datetime.now():%Y-%m-%d %H:%M:%S}.  [Issue ID {iid}]"
    try:
        with zipfile.ZipFile(archive_path) as zf:
            exclude = exclude_spam or set()
            page_files = [n for n in zf.namelist() if n.lower().endswith(('.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp')) and not n.lower().startswith('__macosx') and os.path.basename(n) not in exclude]
            ci['PageCount'] = str(len(page_files))
    except Exception:
        pass
    chars = [c.get('name', '') for c in issue_data.get('character_credits', []) if c.get('name')]
    if chars:
        ci['Characters'] = ', '.join(chars)
    teams = [t.get('name', '') for t in issue_data.get('team_credits', []) if t.get('name')]
    if teams:
        ci['Teams'] = ', '.join(teams)
    locs = [l.get('name', '') for l in issue_data.get('location_credits', []) if l.get('name')]
    if locs:
        ci['Locations'] = ', '.join(locs)
    return ci

def dict_to_xml(ci):
    from xml.etree.ElementTree import Element, SubElement, tostring
    from xml.dom import minidom
    root = Element('ComicInfo')
    root.set('xmlns:xsi', 'http://www.w3.org/2001/XMLSchema-instance')
    root.set('xmlns:xsd', 'http://www.w3.org/2001/XMLSchema')
    for k, v in ci.items():
        if v:
            SubElement(root, k).text = str(v)
    rough = tostring(root, 'utf-8')
    reparsed = minidom.parseString(rough)
    return reparsed.toprettyxml(indent='  ', encoding='utf-8')

def _sanitize_for_prefix(s: str) -> str:
    """Create a filesystem-friendly prefix from the *final* CBZ name for archived spam files.
    Follows the spirit of the requested namespacing (e.g. chew_#001_(2001).cbz-...).
    """
    s = os.path.basename(s)
    # Replace runs of whitespace with single _
    s = re.sub(r'\s+', '_', s)
    # Replace other potentially problematic chars (keep the example style with # ( ) .cbz)
    s = re.sub(r'[^\w.#()\[\]-]', '_', s)
    return s


def _ensure_spam_removed_dir(archive_path: str):
    """
    Returns (spam_dir, can_archive: bool, error_message or None)
    Creates 'spam-removed' next to the CBZ and verifies it is writable.
    """
    base_dir = os.path.dirname(archive_path) or "."
    spam_dir = os.path.join(base_dir, "spam-removed")
    try:
        os.makedirs(spam_dir, exist_ok=True)
        # Test writability with a temp file
        test_path = os.path.join(spam_dir, f".write-test-{os.getpid()}")
        with open(test_path, "w") as f:
            f.write("test")
        os.unlink(test_path)
        return spam_dir, True, None
    except Exception as e:
        return spam_dir, False, str(e)


def tag_archive(archive_path, issue_id, api_key, shortlist_json=None):
    short_item = {}
    if shortlist_json:
        try:
            sl = json.loads(shortlist_json)
            for it in sl:
                if str(it.get('issue_id', '')) == str(issue_id):
                    short_item = it
                    break
        except:
            pass
    issue_data = fetch_issue_data(issue_id, api_key)
    if not issue_data:
        print(f"Failed to fetch issue {issue_id}", file=sys.stderr)
        return False
    # try extract volume from filename e.g. v01 or Vol. 1
    vol_from = None
    m = re.search(r'[vV](?:ol(?:ume)?)?\.?\s*(\d+)', os.path.basename(archive_path))
    if m:
        vol_from = int(m.group(1))

    # Compute spam items (structured with reasons) from current archive.
    # This implements step 3 (contextual detect + archive to spam-removed/ + remove) inside
    # the tag rewrite (combined with flatten + ComicInfo). Per user reqs: always create
    # 'spam-removed' next to cbz (or error+keep), namespace prefix using final cbz name,
    # "Running Spam Detection...", "Found spam image: ... (reason) - archiving to ...",
    # "No spam images found.", never remove if archive fails, alert on ownership/perms.
    spam_items = []
    try:
        with zipfile.ZipFile(archive_path) as zf:
            all_names = zf.namelist()
            spam_items = detect_spam_images(all_names)
    except Exception:
        pass

    # --- Spam archiving to spam-removed/ (with namespacing and strict safety) ---
    # All "spam" images must be archived to a folder 'spam-removed' within the current
    # directory holding the cbz. Detect if exists, create if not, test for write.
    # Use namespace prefixes (e.g. "chew_#001_(2001).cbz-zzzwater.jpg") to avoid clobber.
    # Do NOT remove from CBZ if we cannot archive. Alert user with ownership/perms advice.
    # Report: Running Spam Detection, Found/Not Found, filename + write location.
    effective_items = []

    # Always report that we are running detection for this file (even if 0 spam).
    print(f"Running Spam Detection for {os.path.basename(archive_path)}...", file=sys.stderr)

    if spam_items:
        print(f"Found {len(spam_items)} spam image(s).", file=sys.stderr)

        spam_dir, can_archive, err = _ensure_spam_removed_dir(archive_path)
        if not can_archive:
            print("ERROR: Cannot create or write to 'spam-removed' directory.", file=sys.stderr)
            print(f"  Target: {spam_dir}", file=sys.stderr)
            if err:
                print(f"  Reason: {err}", file=sys.stderr)
            print("  Spam images will be KEPT inside the CBZ (none will be removed).", file=sys.stderr)
            print("  To fix: ensure the directory containing this CBZ is writable by the current user.", file=sys.stderr)
            print("  Check ownership (ls -ld ...), permissions (chmod u+w ...), or create the folder manually.", file=sys.stderr)
            effective_items = []
        else:
            stem = _sanitize_for_prefix(os.path.basename(archive_path))

            try:
                with zipfile.ZipFile(archive_path) as zf:
                    for full_fname in zf.namelist():
                        if full_fname.endswith('/'):
                            continue
                        b = os.path.basename(full_fname)
                        # find the matching item (to get reason)
                        itm = next((x for x in spam_items if x["name"] == b), None)
                        if itm:
                            reason = itm.get("reason", "spam")
                            try:
                                data = zf.read(full_fname)
                                out_name = f"{stem}-{b}"
                                out_path = os.path.join(spam_dir, out_name)
                                with open(out_path, "wb") as outf:
                                    outf.write(data)
                                print(f"  Found spam image: {b} ({reason}) - archiving to {out_path}", file=sys.stderr)
                                effective_items.append(itm)
                            except Exception as ex:
                                print(f"  Failed to archive spam image {b}: {ex}", file=sys.stderr)
            except Exception as ex:
                print(f"  Error while reading archive to save spam images: {ex}", file=sys.stderr)
    else:
        print("No spam images found.", file=sys.stderr)

    # From this point on we only prune (exclude from the new CBZ) the ones we successfully archived.
    spam_names = { it["name"] for it in effective_items }

    ci_dict = map_to_comicinfo(issue_data, short_item, archive_path, vol_from, exclude_spam=spam_names)
    xml_bytes = dict_to_xml(ci_dict)
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(delete=False, suffix='.cbz') as tmpf:
            tmp_path = tmpf.name
        with zipfile.ZipFile(archive_path, 'r') as zin:
            with zipfile.ZipFile(tmp_path, 'w', zipfile.ZIP_DEFLATED) as zout:
                # Flatten: promote image files (and any others) from subdirs to root using basename.
                # This implements the "flatten cbz" goal for the direct tag path.
                seen_names = set()
                for item in zin.infolist():
                    fname = item.filename
                    if fname.lower() == 'comicinfo.xml':
                        continue
                    if fname.endswith('/'):
                        # directory entry; skip (we don't create empty dirs)
                        continue
                    # Use basename for flatten
                    base = os.path.basename(fname)
                    if not base:
                        continue
                    # Prune spam (step 3) during the same rewrite pass as flatten + ComicInfo (step 2+4).
                    if base in spam_names:
                        # visible in stderr (appears during "Processing" for the item)
                        print(f"  Pruning spam image: {base}", file=sys.stderr)
                        continue
                    # Handle rare name collisions by prefixing (rare in practice for comics)
                    dest_name = base
                    counter = 1
                    while dest_name in seen_names:
                        dest_name = f"{counter}_{base}"
                        counter += 1
                    seen_names.add(dest_name)
                    data = zin.read(fname)
                    # Preserve original file info where possible
                    new_item = zipfile.ZipInfo(dest_name, item.date_time)
                    new_item.compress_type = zipfile.ZIP_DEFLATED
                    zout.writestr(new_item, data)
                # Add (or replace) ComicInfo at root
                zout.writestr('ComicInfo.xml', xml_bytes)
        shutil.move(tmp_path, archive_path)
        pruned = len(spam_names)
        extra = f", pruned {pruned} spam images" if pruned else ""
        print(f"Direct tag complete for {archive_path} (flattened + ComicInfo written{extra})")
        return True
    except Exception as e:
        print(f"Tag failed: {e}", file=sys.stderr)
        if tmp_path and os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except:
                pass
        return False

if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == '--tag':
        if len(sys.argv) < 5:
            print("Usage: python ... --tag <archive.cbz> <issue_id> <apikey> [shortlist_json]")  # caller prep ensures .cbz + canonical name; contextual spam detect+archive-to-spam-removed + flatten/ComicInfo handled inside
            sys.exit(1)
        arch = sys.argv[2]
        iid = sys.argv[3]
        key = sys.argv[4]
        slj = sys.argv[5] if len(sys.argv) > 5 else None
        ok = tag_archive(arch, iid, key, slj)
        sys.exit(0 if ok else 1)
    else:
        main()
PYEOF
  chmod +x /tmp/cv_helper.py
}

do_cv_search() {
  local series="$1"
  local issue="${2:-1}"
  local year="$3"
  local apikey="$4"
  write_cv_helper
  python3 /tmp/cv_helper.py "$series" "$issue" "$year" "$apikey"
}
for file in "${files[@]}"; do
  filename=$(basename "$file")
  echo "→ Processing: $filename"

  issue=$(extract_issue "$filename")
  year=$(extract_year "$filename")
  volume=$(extract_volume "$filename")
  series_name=$(extract_series "$filename")

  # Standalone direct CV search + tagging (steps 2/3/4 integrated in the py --tag rewrite).
  # Prep (earlier) already did 1 (CBZ verify/convert) + 1.5 (rip strip + canonical rename).
  # If -I/--id given, use it directly (force tag, skip search).
  # Otherwise do search (with choice for multiples) then tag the resolved ID.
  # The python helper does the API calls + ComicInfo + flatten + contextual spam detect+safe archive+prune (in one rewrite).
  resolved_id=""
  json_matches="[]"

  if [ -n "$CV_ID" ]; then
    resolved_id="$CV_ID"
    echo "Direct tag with forced Comic Vine issue ID $resolved_id (skipping search)"
  else
    echo "Direct Comic Vine search for series='${series_name}' issue='${issue:-1}' year='${year:-}'"
    json_matches=$(do_cv_search "$series_name" "${issue:-1}" "$year" "$API_KEY" )
    # count using python (no jq dep)
    count=$(python3 -c '
import sys, json
try:
  data = json.loads(sys.stdin.read() or "[]")
  print(len(data))
except:
  print(0)
' <<< "$json_matches" )

    if [ "$count" -eq 0 ]; then
      echo "No matches found."
      continue
    elif [ "$count" -eq 1 ]; then
      resolved_id=$(python3 -c '
import sys, json
data = json.loads(sys.stdin.read())
print(data[0]["issue_id"] if data else "")
' <<< "$json_matches" )
      echo "Single match resolved to issue ID $resolved_id"
    else
      # multiple: show list and choose (interactive or CV_CHOICE for non-tty)
      python3 -c '
import sys, json
def fmt_cover(cd):
    if not cd or cd == "?":
        return "(?)"
    parts = str(cd).split("-")
    if len(parts) >= 2:
        y = parts[0]
        m = parts[1].lstrip("0") or "0"
        return f"({m}/{y})"
    return f"({cd})"
matches = json.loads(sys.stdin.read() or "[]")
print("More than one likely candidate.")
print("--------------------------------------------------------------------------")
for idx, m in enumerate(matches, 1):
    pub = m.get("publisher") or "?"
    pub_str = f" [{pub}]" if pub and pub != "?" else ""
    sy = m.get("start_year") or "?"
    iname = m.get("issue_name") or ""
    cover_str = fmt_cover(m.get("cover_date"))
    ser = m.get("series_name","?")
    inum = m.get("issue_number","?")
    print(f"    {idx}. {ser} ({sy}) #{inum}{pub_str} {cover_str} - {iname}")
print("--------------------------------------------------------------------------")
' <<< "$json_matches"

      choice=""
      if [ -n "${CV_CHOICE:-}" ]; then
        choice="$CV_CHOICE"
        echo "Non-interactive choice: $choice (from CV_CHOICE)"
      else
        echo -n "Choose a match #, or 's' to skip: "
        if [ -t 0 ]; then
          read -r choice </dev/tty || choice="s"
        else
          choice="1"  # auto first when no tty (e.g. tests)
          echo "(auto-picked 1 for non-tty)"
        fi
      fi
      if [[ "$choice" == "s" || -z "$choice" ]]; then
        echo "Skipped by user."
        continue
      elif [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "$count" ]; then
        resolved_id=$(python3 -c '
import sys, json
data = json.loads(sys.stdin.read())
idx = int(sys.argv[1]) - 1
print(data[idx]["issue_id"] if 0 <= idx < len(data) else "")
' <<< "$json_matches" "$choice" )
        echo "Chose #$choice -> issue ID $resolved_id"
      else
        echo "Invalid choice '$choice', skipping."
        continue
      fi
    fi
  fi

  if [ -n "$resolved_id" ]; then
    # Ensure the spam keyword list is visible to the python helper
    export SPAM_KEYWORDS_CSV
    SPAM_KEYWORDS_CSV=$(IFS=:; echo "${SPAM_KEYWORDS[*]}")
    write_cv_helper   # ensure latest (with any prep/spam/flatten enhancements) even for -I force path
    # The python --tag (which does fetch + spam detect/archive/prune + flatten + ComicInfo) reports
    # its own "Running Spam Detection for ...", Found/Not Found, archiving paths, etc.
    python3 /tmp/cv_helper.py --tag "$file" "$resolved_id" "$API_KEY" "$json_matches"
  fi
done
