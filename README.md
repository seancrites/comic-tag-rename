# comic-rename-tag

**Ethos**: I created this because I needed a tool that wasn't available in the form I wanted. Existing solutions (like ComicTagger) worked but did far too much (full reader, cataloger, GUI, etc.). This is a personal, minimal tool focused *only* on easily renaming and tagging comics. If it helps you or the code inspires other projects, great - enjoy it. But it wasn't built for the masses.

Monolithic CLI tool for the full comic archive pipeline: canonical rename, CBR→CBZ conversion, flattening, contextual spam removal, and direct Comic Vine tagging with ComicInfo.xml.

## Goals of the Project

- Make renaming and tagging comics simple and reliable from the command line.
- Provide a direct Comic Vine path to metadata lookup and selection that reproduces (and improves on) the disambiguation behavior of tools like ComicTagger, without depending on it for the final tagging.
- Handle common archive hygiene: flattening internal directory structures, removing "spam" images added by release groups.
- Support CBR → CBZ conversion safely.
- Be self-contained where possible (the direct path uses only Python stdlib + your Comic Vine API key; requires Python 3.10+).
- Stay focused and lightweight - no bloat.

## Philosophy / Ethos

I created this as a personal tool because I needed rename + tag functionality without the overhead of full-featured applications (readers, catalogs, GUIs, etc.). The direct mode exists specifically to do the Comic Vine work independently.

It is intentionally focused and lightweight. If it solves your problem too, or the code helps inspire your own projects, great - use it and enjoy. The primary purpose was (and is) my own workflow.

## Background

This tool originally started life as a thin wrapper around [comictagger](https://github.com/comictagger/comictagger).

The initial version added convenience features such as:

- Automatic extraction of series, issue, volume, and year from filenames.
- Passing `-m` metadata overrides and `--id` support to comictagger.
- Handling single files vs. directories.

As my needs evolved, several factors drove the project toward its current fully standalone form:

- A strong preference for a minimal tool focused *solely* on renaming and tagging comics — without the broader functionality of comictagger (comic reader, cataloger, GUI, etc.).
- Practical problems with comictagger's built-in name-based search and disambiguation for certain real-world files (e.g. "Transformers v01 - Robots in Disguise (2024).cbz" matching multiple 2024 series).
- The desire for a reliable, direct Comic Vine integration that could be controlled and understood without relying on an external binary for the core lookup and tagging logic.

This led to the current implementation, which performs direct Comic Vine API calls (replicating the effective two-phase search + filtering approach), presents choices when needed, fetches full issue details, generates `ComicInfo.xml`, flattens archive contents to the root when writing, and writes the metadata — all without invoking comictagger at all.

The result is a single focused script that does exactly what I needed for my own workflow. If others find it useful or the code provides a useful reference, that's a welcome bonus.

## The Tool

**comic-rename-tag.sh** is a single monolithic script. Everything is inlined — no calls to other scripts at runtime. It performs the full pipeline internally:

- CBR → CBZ conversion (when the required unrar + zip tools are available)
- Rip/dist group stripping + canonical rename to `Name #001 (YEAR).cbz`
- Internal flattening
- Contextual spam image detection and safe removal (archived to `spam-removed/`)
- Direct Comic Vine search/tag + ComicInfo.xml writing

`-I` (force Comic Vine ID) is supported.

## Quick Start

```bash
# Make executable
chmod +x comic-rename-tag.sh

# Recommended: standalone direct CV (no comictagger at all)
./comic-rename-tag.sh "Some Series #001 (2020).cbz"

# .cbr is fully supported (monolithic): convert (if unrar + zip present) + canonical
# rename (strips (Digital) etc, forces #001 (YEAR).cbz) + flatten + spam prune + tag
./comic-rename-tag.sh "Some Issue (2011) (Digital) (DR & Quinch-Empire).cbr"

# Force a known Comic Vine issue ID (direct tag, skips search; still gets hygiene)
./comic-rename-tag.sh -I 1062954 "file.cbz"

# Batch over a folder (full pipeline on every item)
./comic-rename-tag.sh "/path/to/comics/"
```

See the header comments in the script for detailed options and examples.

## Direct Comic Vine Mode (Standalone)

`comic-rename-tag.sh` performs Comic Vine searches itself using a high-level strategy inspired by ComicTagger (broad volume search, client-side filtering for year/name/publisher, then efficient batched issue lookup using multi-volume filters).

This is the heart of the "no bloat" ethos: you get reliable lookup and tagging *without* pulling in a full-featured app that includes readers, catalogs, GUIs, etc. The script is fully self-contained for its rename+tag purpose.

- Interactive choice when multiple good matches (or use `CV_CHOICE=N` for non-interactive).
- On selection (or when using `-I` to force an ID), does a direct issue fetch, builds ComicInfo.xml (including volume from `vXX` in filename, credits, characters, summary, provenance notes, PageCount post-prune, etc.), and writes it into the archive. The same rewrite pass also flattens (to CBZ root) and prunes detected spam.
- **Full monolithic pipeline**: CBR convert (when unrar + zip available; detected on demand), canonical outer rename (rip-group strip + `Name #001 (YEAR).cbz`), flatten, spam prune, and CV tag+ComicInfo all happen inside this one script with no external calls.
- **No comictagger at all** — this is the clean standalone implementation.
- Place your Comic Vine API key in a file named `api.key` (either in the current directory or next to the script).

See the Background section (and the script header) for the relationship to ComicTagger and the fork history. The implementation is a clean re-write for this focused use case.

## Flattening & Spam Removal

`comic-rename-tag.sh` performs flattening and spam removal **automatically** as part of its core tagging process (no separate step or extra tools required).

### Flattening

During the archive rewrite pass (the same pass that injects `ComicInfo.xml`), all files are promoted to the root of the CBZ. Any internal subdirectories are discarded (their contents are moved up by basename). Empty directories are not recreated. This produces a clean, flat archive structure that most readers and catalogers prefer.

### Spam Image Detection (Automatic)

When `comic-rename-tag.sh` rewrites an archive (during tagging), it runs a **contextual, per-archive** spam detector on the list of files inside the CBZ. This is the result of deep analysis on real collections and is the primary method used by the tagger.

**How the contextual detector works (technical details):**

1. Collect every filename in the archive and filter to image files (`.jpg`, `.jpeg`, `.png`, `.gif`, `.webp`, `.bmp`), ignoring `__MACOSX` junk. Work with **basenames** (internal directory structure is ignored for the decision, consistent with the flattening that also happens in the same pass).

2. **Tokenize** the basenames (extract alphabetic segments of length >= 3, e.g. "chew", "001", "demon", "chicken", "poyo", "v01", "revival", etc.).

3. Compute frequency of these tokens across *all images in this one archive*. Identify the **dominant context tokens** — those that appear in a strong majority (roughly ≥55%) of the images after filtering ultra-generic tokens ("jpg", "img", "page", "cover", etc.). These tokens form the "naming signature" of the legitimate/main content for *this specific archive*.

4. Use **string similarity** (difflib.SequenceMatcher) to find a tight "core cluster" of names that are similar to each other. This cluster represents the typical naming style/shape of the real pages in the archive. A rough common prefix/shape is also derived from the cluster.

5. For each image, decide if it is a **contextual outlier**:
   - It lacks any of the dominant tokens discovered for this archive, **and**
   - It has low similarity to the core naming cluster.

6. A weak **structural signal** is also applied: if the image appears among the very last entries in the zip's internal listing order (insertion order) *and* is already a name outlier, this increases confidence (scanners frequently append junk at the end).

7. **Hybrid with keywords**: Any image whose basename matches one of the user-serviceable `SPAM_KEYWORDS` (see below) is also flagged. This gives an easy way to force specific patterns on top of the smart per-archive analysis.

The detector is deliberately conservative. Legitimate collected alternate/variant covers are usually kept because they still share the dominant tokens or overall name shape of the main content in that archive.

**During the process the tagger prints:**

- `Running Spam Detection for <cbz-name>...`
- `Found N spam image(s).` or `No spam images found.`
- For each successfully archived: `Found spam image: <name> (<reason>) - archiving to <full path in spam-removed/>`
- The familiar `Pruning spam image: <name>` (during the rewrite) for those removed from the CBZ.

**Spam archiving to `spam-removed/` (with namespacing and safety):**

All spam images that the detector decides to remove are first **archived** (saved as individual files) to a folder called `spam-removed` in the same directory as the CBZ being processed.

- The folder is created if it does not exist.
- Writability is tested (a small temp file is written and removed).
- If the folder cannot be created or written (permissions, ownership, read-only filesystem, etc.), **no spam is removed from the CBZ**. A detailed error is printed with actionable advice ("check ownership (ls -ld), permissions (chmod u+w), create the folder manually...").
- Successfully archived spam files use a **namespaced prefix** based on the *final* output CBZ name (after any canonical rename step) to avoid collisions and make re-insertion easy:
  - Example: processing `ExampleSeries #001 (2001).cbz` with internal spam `zzzwater.jpg` → the spam is saved as `spam-removed/ExampleSeries_#001_(2001).cbz-zzzwater.jpg`
  - Spaces become `_`; other problematic filesystem characters are sanitized while keeping the result readable.
- Only images that were successfully written to `spam-removed/` are actually skipped (pruned) in the rewritten CBZ.
- `PageCount` in the generated `ComicInfo.xml` is calculated after the (archived) spam images have been excluded.

This design lets you inspect what was removed and easily re-insert a file if the detector made a mistake.

The `SPAM_KEYWORDS` list at the top of `comic-rename-tag.sh` (and the exported `SPAM_KEYWORDS_CSV`) remains user-serviceable and is used as a hybrid signal on top of the contextual analysis. You can still add/remove entries to influence detection without changing the core logic.

The spam handling in `comic-rename-tag.sh` (contextual detection + safe sidecar archiving) is designed to be lightweight so that the whole "convert → canonical rename → flatten → prune+archive-spam → tag" pipeline can run in a single archive rewrite. The only external tools needed are those for optional CBR conversion (`unrar` + `zip`) and CBZ verification (`unzip`); everything else (including the Comic Vine integration) is self-contained stdlib Python + bash.

If you want more advanced or interactive spam review, you can explore other tools (including visual inspection scripts), but this project focuses on the automatic path inside the monolithic `comic-rename-tag.sh`.

## Requirements

**Always required:**

- `bash` + common core utilities (`sed`, `tr`, `mktemp`, `dirname`, `realpath` (optional but used if present), etc.)
- **`python3` >= 3.10** — the script and its embedded helper use **only** the Python standard library (no third-party packages via pip or otherwise). This tool was written and tested against **Python 3.10.12**.
- `unzip` (the command-line utility) — used during the prep phase to verify that input/output files are valid CBZ archives.

**Only required if you process `.cbr` files (CBR → CBZ conversion):**

- `unrar` — the official version from rarlab.com (do **not** use "unrar-free" or 7-Zip's unrar; the script detects and warns if the wrong one is present).
- `zip` — used to create the new CBZ during conversion.

**For any Comic Vine search or tagging:**

- A Comic Vine API key (sign up for free at https://comicvine.gamespot.com/api/).  
  Create a file named exactly `api.key` containing **only** the key (no extra whitespace or text). The script looks for it in:
  - The current working directory, **or**
  - The same directory as `comic-rename-tag.sh`.

**Preflight checks:**

The script runs early preflight checks for `python3` (presence + minimum version + key stdlib modules) and `unzip`. It will print a clear error and exit if they are missing.  
CBR conversion tools (`unrar` + `zip`) are checked lazily only when a `.cbr` file is encountered.

## Installation / Publishing Notes

Clone or download `comic-rename-tag.sh`.

This project is licensed under the GNU General Public License v3.0 (see LICENSE).

## Attribution

The direct CV lookup strategy is inspired by ComicTagger (<https://github.com/comictagger/comictagger>). See the script headers (especially comic-rename-tag.sh) for the h/t and full details — no substantial code was copied; this is a behavioral re-implementation using stdlib.

## Contributing / Future

Pull requests welcome for:

- Improved spam keyword list or additional safe automatic heuristics (while keeping the conservative "do no harm" approach used by the tagger).
- Enhanced flattening in the tag path.
- More ComicInfo fields / better mapping.
- Support for additional metadata formats.
- Tests, packaging, etc.

The explicit goals include making renaming/tagging easy, reliable spam removal, and archive flattening as first-class operations.

## Disclaimer

Use at your own risk. Always back up your comics. The direct path and tagging aim to produce high-quality ComicInfo.xml but results depend on the accuracy of Comic Vine data and your filename parsing.
