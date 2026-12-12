#!/usr/bin/env bash
# Build the honcho image locally from the upstream repo.
# Run on TrueNAS before first Portainer deploy, and again when upgrading.
set -euo pipefail

TAG=v3.6.2
IMAGE=honcho
TMPDIR=$(mktemp -d)
trap "rm -rf ${TMPDIR}" EXIT

echo "Cloning plastic-labs/honcho at ${TAG}..."
git clone --depth 1 --branch "${TAG}" https://github.com/plastic-labs/honcho.git "${TMPDIR}/honcho"

# CVE-2026-48710 (starlette BadHost) is fixed upstream since v3.3.0 (starlette 1.6.0),
# so no build-time patch is applied for it.

# ---------------------------------------------------------------------------
# Dependency security pins (2026-12-11 audit of the v3.6.2 uv.lock).
# Each entry is "package==minimum-fixed-version". A package is only upgraded when
# the locked version is older, so bumping TAG to a release that already ships a
# newer version never downgrades anything. Remove entries once upstream catches up.
#   json-repair  GHSA-xf7x-x43h-rpqh  unbounded CPU via circular schema $ref
#   pypdf        7 CVEs (CVE-2026-119203..119209)  crafted-PDF CPU/memory DoS
#   pyjwt        16+ advisories (JWKS / mixed-algorithm / parsing)
#   urllib3, aiohttp, cryptography, pyasn1, multidict, opentelemetry-api,
#   pydantic-settings: see pip-audit output
# NOT fixable: orjson 3.11.9 (PYSEC-2026-4403/4405/4406) has no patched release as
# of this date; it is only pulled in by the optional chromadb/turbopuffer backends,
# which this stack does not use (pgvector).
# ---------------------------------------------------------------------------
SECURITY_PINS=(
    "json-repair==0.60.1"
    "pypdf==6.21.4"
    "pyjwt==2.15.1"
    "urllib3==2.8.0"
    "aiohttp==3.14.4"
    "cryptography==50.0.0"
    "pyasn1==0.6.5"
    "multidict==6.9.1"
    "opentelemetry-api==1.45.2"
    "pydantic-settings==2.14.2"
)

locked_version() {  # $1 = package name
    grep -A1 "^name = \"$1\"\$" "${TMPDIR}/honcho/uv.lock" | grep '^version' | head -1 | sed 's/.*"\(.*\)"/\1/'
}

UPGRADE_ARGS=()
for pin in "${SECURITY_PINS[@]}"; do
    pkg="${pin%%==*}"; want="${pin##*==}"
    have="$(locked_version "${pkg}")"
    if [ -z "${have}" ]; then
        echo "NOTE: ${pkg} is not in uv.lock; skipping pin."
    elif printf '%s\n%s\n' "${want}" "${have}" | sort -V -C 2>/dev/null; then
        echo "OK:   ${pkg} ${have} (>= ${want}), no patch needed."
    else
        echo "PATCH: ${pkg} ${have} -> ${want}"
        UPGRADE_ARGS+=(--upgrade-package "${pin}")
    fi
done

if [ "${#UPGRADE_ARGS[@]}" -gt 0 ]; then
    # uv version matches the one in upstream's Dockerfile so uv.lock stays compatible.
    docker run --rm \
        -v "${TMPDIR}/honcho:/app" \
        -w /app \
        python:3.13-slim-bookworm \
        bash -c "pip install --quiet uv==0.13.5 && uv lock ${UPGRADE_ARGS[*]}"
    for pin in "${SECURITY_PINS[@]}"; do
        pkg="${pin%%==*}"; want="${pin##*==}"
        have="$(locked_version "${pkg}")"
        if [ -n "${have}" ] && ! printf '%s\n%s\n' "${want}" "${have}" | sort -V -C 2>/dev/null; then
            echo "ERROR: failed to upgrade ${pkg} to >=${want} (got ${have})." >&2
            exit 1
        fi
    done
fi

# --pull refreshes the python:3.13-slim-bookworm base (CPython and Debian security
# patches) and --no-cache stops stale layers from keeping old packages.
echo "Building ${IMAGE}:${TAG}..."
docker build --pull --no-cache -t "${IMAGE}:${TAG}" -t "${IMAGE}:latest" "${TMPDIR}/honcho"

echo "Done."
docker images "${IMAGE}"
