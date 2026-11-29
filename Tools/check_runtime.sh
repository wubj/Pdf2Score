#!/bin/bash
# Refuse to package a runtime that no longer matches its requirements file.
#
#   ./Tools/check_runtime.sh <runtime-dir> <requirements-file>
#
# build/runtime-* is a cache: it survives for months, and nothing rebuilds it
# when the pinned version changes. That silence has cost twice — a bash bug
# made a from-scratch arm64 build impossible without anyone noticing, because
# the directory already existed; and after the move to homr 0.7.1 the Intel
# runtime stayed on 0.7.0, which would have produced a disk image that fails
# on the first conversion. Both were invisible until something forced a real
# rebuild. This turns that into a build error.
set -euo pipefail

RUNTIME="${1:?usage: check_runtime.sh <runtime-dir> <requirements-file>}"
REQUIREMENTS="${2:?usage: check_runtime.sh <runtime-dir> <requirements-file>}"

# "homr[cpu]==0.7.1" and "homr==0.7.1" both pin the same thing.
WANT="$(sed -n 's/^homr\(\[[a-z,]*\]\)\{0,1\}==\([0-9][0-9.]*\).*/\2/p' "$REQUIREMENTS" | head -1)"
if [ -z "$WANT" ]; then
    echo "error: no pinned homr version in $REQUIREMENTS" >&2
    exit 1
fi

INSTALLED="$(find "$RUNTIME"/python/lib/python*/site-packages \
    -maxdepth 1 -name 'homr-*.dist-info' -print 2>/dev/null | head -1)"
if [ -z "$INSTALLED" ]; then
    echo "error: no homr installed in $RUNTIME" >&2
    echo "       run: ./Tools/build_runtime.sh" >&2
    exit 1
fi

HAVE="$(basename "$INSTALLED" | sed 's/^homr-//; s/\.dist-info$//')"
if [ "$HAVE" != "$WANT" ]; then
    echo "error: $RUNTIME has homr $HAVE, but $REQUIREMENTS pins $WANT" >&2
    echo "       the cached runtime is stale — rebuild it:" >&2
    echo "       ./Tools/build_runtime.sh $(basename "$RUNTIME" | sed 's/^runtime-//')" >&2
    exit 1
fi

echo "runtime check: homr $HAVE matches $(basename "$REQUIREMENTS")"
