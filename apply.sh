#!/bin/bash
#
# PG+ 2026 Patch Applicator
# Usage: ./apply.sh [--dry-run] [--category CAT] [--fuzz FUZZ] /path/to/your/pgplus/src
#
# Applies patches from the series file to your PG+ source tree.
# Run --dry-run first to see what will apply cleanly.
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DRY_RUN=0
CATEGORY=""
FUZZ=2
TARGET=""
REJECT_DIR=""

usage() {
    echo "Usage: $0 [OPTIONS] /path/to/your/pgplus/src"
    echo ""
    echo "Options:"
    echo "  --dry-run          Test patches without applying"
    echo "  --category CAT     Apply only patches from category (e.g., 04-network)"
    echo "  --fuzz N           Set patch fuzz factor (default: 2)"
    echo "  --reject-dir DIR   Save reject files to DIR instead of in-place"
    echo "  -h, --help         Show this help"
    echo ""
    echo "Categories:"
    echo "  00-version             Version bump to 2026.1.0"
    echo "  01-compiler-warnings   GCC 10+ warning fixes"
    echo "  02-buffer-hardening    sprintf -> snprintf"
    echo "  03-security            Command injection fix"
    echo "  04-network             getaddrinfo, bulk reads, poll()"
    echo "  05-password            DES -> SHA-512 upgrade"
    echo "  06-intercom            Intercom server hardening"
    echo "  07-build               Makefile fixes (-fcommon, wc display)"
    echo "  08-modern-compat       Symbol renames, includes, platform portability"
    echo "  09-code-quality        64-bit safety, format strings, bug fixes"
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)   DRY_RUN=1; shift ;;
        --category)  CATEGORY="$2"; shift 2 ;;
        --fuzz)      FUZZ="$2"; shift 2 ;;
        --reject-dir) REJECT_DIR="$2"; shift 2 ;;
        -h|--help)   usage ;;
        *)           TARGET="$1"; shift ;;
    esac
done

if [[ -z "$TARGET" ]]; then
    echo "Error: No target directory specified."
    echo "Run with --help for usage."
    exit 1
fi

if [[ ! -d "$TARGET" ]]; then
    echo "Error: $TARGET is not a directory."
    exit 1
fi

# Check for required files
if [[ ! -f "$TARGET/socket.c" ]] && [[ ! -f "$TARGET/glue.c" ]]; then
    echo "Warning: $TARGET does not look like a PG+ src directory."
    echo "Expected to find socket.c or glue.c"
    read -rp "Continue anyway? [y/N] " ans
    [[ "$ans" =~ ^[yY] ]] || exit 1
fi

APPLIED=0
FAILED=0
SKIPPED=0

# For dry-run mode, work on a temporary copy so sequential patches
# see the cumulative effect of earlier patches (just like real application)
if [[ $DRY_RUN -eq 1 ]]; then
    DRY_TARGET=$(mktemp -d)
    cp -a "$TARGET" "$DRY_TARGET/src"
    # Also copy parent-level files that MANUAL directives might target
    if [[ -d "$TARGET/.." ]]; then
        for f in "$TARGET"/../files "$TARGET"/../doc; do
            [[ -e "$f" ]] && cp -a "$f" "$DRY_TARGET/"
        done
    fi
    WORK_TARGET="$DRY_TARGET/src"
    trap 'rm -rf "$DRY_TARGET"' EXIT
else
    WORK_TARGET="$TARGET"
fi

# Read series file, skip comments and blank lines
while IFS= read -r line; do
    # Skip blank lines
    [[ -z "${line// /}" ]] && continue

    # Handle MANUAL file copy directives
    if [[ "$line" =~ ^#\ MANUAL:\ cp\ (.+)\ (.+)$ ]]; then
        src="$SCRIPT_DIR/${BASH_REMATCH[1]}"
        dst="$WORK_TARGET/../${BASH_REMATCH[2]}"
        if [[ $DRY_RUN -eq 1 ]]; then
            if [[ -f "$src" ]]; then
                cp "$src" "$dst" 2>/dev/null || true
                echo "  OK  [copy] ${BASH_REMATCH[2]}"
                APPLIED=$((APPLIED + 1))
            else
                echo "FAIL  [copy] ${BASH_REMATCH[2]} (source missing)"
                FAILED=$((FAILED + 1))
            fi
        else
            echo -n "Copying ${BASH_REMATCH[2]} ... "
            if cp "$src" "$dst" 2>/dev/null; then
                echo "OK"
                APPLIED=$((APPLIED + 1))
            else
                echo "FAILED"
                FAILED=$((FAILED + 1))
            fi
        fi
        continue
    fi

    # Skip other comments
    [[ "$line" =~ ^[[:space:]]*# ]] && continue

    patch_path="$SCRIPT_DIR/$line"

    # Filter by category if specified
    if [[ -n "$CATEGORY" ]]; then
        if [[ "$line" != *"$CATEGORY"* ]]; then
            continue
        fi
    fi

    if [[ ! -f "$patch_path" ]]; then
        echo "MISSING: $line"
        FAILED=$((FAILED + 1))
        continue
    fi

    patch_name=$(basename "$line" .patch)
    category=$(echo "$line" | grep -oP 'patches/\K[^/]+')

    if [[ $DRY_RUN -eq 1 ]]; then
        # Apply to the temp copy so later patches see cumulative changes
        if patch -p1 --fuzz="$FUZZ" -d "$WORK_TARGET" < "$patch_path" > /dev/null 2>&1; then
            echo "  OK  [$category] $patch_name"
            APPLIED=$((APPLIED + 1))
        else
            echo "FAIL  [$category] $patch_name"
            FAILED=$((FAILED + 1))
        fi
    else
        echo -n "Applying [$category] $patch_name ... "
        REJECT_ARGS=""
        if [[ -n "$REJECT_DIR" ]]; then
            mkdir -p "$REJECT_DIR"
            REJECT_ARGS="--reject-file=$REJECT_DIR/${patch_name}.rej"
        fi
        if patch -p1 --fuzz="$FUZZ" $REJECT_ARGS -d "$WORK_TARGET" < "$patch_path"; then
            echo "OK"
            APPLIED=$((APPLIED + 1))
        else
            echo "FAILED (check .rej files)"
            FAILED=$((FAILED + 1))
        fi
    fi
done < "$SCRIPT_DIR/series"

# === Install talkerctl ===
TALKERCTL_SRC="$SCRIPT_DIR/patches/ctl"
TALKERCTL_DST="$WORK_TARGET/../bin/ctl"
if [[ -f "$TALKERCTL_SRC" ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
        if [[ -d "$(dirname "$TALKERCTL_DST")" ]]; then
            echo "  OK  [install] bin/ctl"
        else
            echo "SKIP  [install] bin/ctl (bin/ directory not found)"
        fi
    else
        if [[ -d "$(dirname "$TALKERCTL_DST")" ]]; then
            echo -n "Installing bin/ctl ... "
            if cp "$TALKERCTL_SRC" "$TALKERCTL_DST" && chmod 755 "$TALKERCTL_DST"; then
                echo "OK"
                APPLIED=$((APPLIED + 1))
            else
                echo "FAILED"
                FAILED=$((FAILED + 1))
            fi
        else
            echo "Skipping talkerctl install (bin/ directory not found)"
        fi
    fi
fi

# === Post-patch: Fix generated Makefile if needed ===
# If the stub Makefile is present (contains "first_run"), the user hasn't
# run the OOBE yet - don't touch it. The patched Makefile.template will
# generate a correct Makefile when they do.
# If it's the real generated Makefile, patch it directly since the template
# fixes only take effect on the next "make newos".

MAKEFILE_FIXES=0
if [[ -f "$WORK_TARGET/Makefile" ]] && grep -q "first_run" "$WORK_TARGET/Makefile" 2>/dev/null; then
    echo ""
    echo "OOB Makefile detected (not yet configured) - skipping Makefile fixes."
elif [[ -f "$WORK_TARGET/Makefile" ]]; then
    echo ""
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "=== Post-patch: Fixing generated Makefile ==="
    else
        echo "=== Post-patch: Fixing generated Makefile ==="
    fi
    if grep -q '\-Wl,\-qmagic' "$WORK_TARGET/Makefile" 2>/dev/null; then
        [[ $DRY_RUN -eq 1 ]] && echo "  FIX  [Makefile] Remove obsolete -Wl,-qmagic linker flag" || echo -n "Removing -Wl,-qmagic ... "
        sed -i 's/LIBS\t= -Wl,-qmagic/LIBS\t=/' "$WORK_TARGET/Makefile"
        [[ $DRY_RUN -eq 0 ]] && echo "OK"
        MAKEFILE_FIXES=$((MAKEFILE_FIXES + 1))
    fi
    if ! grep -q '\-fcommon' "$WORK_TARGET/Makefile" 2>/dev/null; then
        [[ $DRY_RUN -eq 1 ]] && echo "  FIX  [Makefile] Add -fcommon for GCC 10+ compatibility" || echo -n "Adding -fcommon ... "
        sed -i 's/-Wno-pointer-arith \$(OS_SPECIFIC_CFLAGS)/-Wno-pointer-arith -fcommon $(OS_SPECIFIC_CFLAGS)/' "$WORK_TARGET/Makefile"
        [[ $DRY_RUN -eq 0 ]] && echo "OK"
        MAKEFILE_FIXES=$((MAKEFILE_FIXES + 1))
    fi
    if grep -q 'wc -l \$\*\.c | cut' "$WORK_TARGET/Makefile" 2>/dev/null; then
        [[ $DRY_RUN -eq 1 ]] && echo "  FIX  [Makefile] Fix wc -l display format" || echo -n "Fixing wc -l display ... "
        sed -i 's/wc -l \$\*\.c | cut -b4-8/wc -l < $*.c/' "$WORK_TARGET/Makefile"
        [[ $DRY_RUN -eq 0 ]] && echo "OK"
        MAKEFILE_FIXES=$((MAKEFILE_FIXES + 1))
    fi
    if [[ $MAKEFILE_FIXES -eq 0 ]]; then
        echo "Generated Makefile already up to date."
    fi
    APPLIED=$((APPLIED + MAKEFILE_FIXES))
fi

echo ""
echo "=== Summary ==="
echo "Applied: $APPLIED"
echo "Failed:  $FAILED"

if [[ $DRY_RUN -eq 1 ]] && [[ $FAILED -gt 0 ]]; then
    echo ""
    echo "Some patches won't apply cleanly. Options:"
    echo "  1. Try per-file sub-patches in 01-compiler-warnings/*-per-file/"
    echo "  2. Use --fuzz 3 for more flexibility"
    echo "  3. Apply manually with: patch -p1 --reject < patch.patch"
fi

exit $FAILED
