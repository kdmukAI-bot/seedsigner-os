#!/bin/sh
#
# embit's ctypes bindings work only with the libsecp256k1 commit they were
# written for. The fork names that commit, and the sha256 of its archive, in
# secp256k1/sources.mk. This script stops the build if the secp256k1 package
# builds any other source.
#
# Usage: check-secp256k1-pin.sh <sources.mk> <SECP256K1_SITE> <SECP256K1_VERSION> <secp256k1.hash>

set -eu

SOURCES="$1"
SITE="$2"
VERSION="$3"
HASH_FILE="$4"

fail() {
	echo "ERROR: check-secp256k1-pin: $1" >&2
	exit 1
}

[ -f "${SOURCES}" ] || fail "${SOURCES} not found; this embit has no sources file"

value() {
	sed -n "s/^$1[[:space:]]*=[[:space:]]*//p" "${SOURCES}" | tr -d '\r'
}

REPO="$(value BITCOIN_CORE_REPO)"
COMMIT="$(value BITCOIN_CORE_COMMIT)"
SHA256="$(value BITCOIN_CORE_SHA256)"

[ -n "${REPO}" ] && [ -n "${COMMIT}" ] && [ -n "${SHA256}" ] \
	|| fail "${SOURCES} has no complete BITCOIN_CORE_* entry"

[ "${SITE}" = "https://github.com/${REPO}/archive/${COMMIT}" ] \
	|| fail "the secp256k1 package downloads from ${SITE}; embit expects https://github.com/${REPO}/archive/${COMMIT}"

[ "${VERSION}" = "${COMMIT}" ] \
	|| fail "the secp256k1 package builds ${VERSION}; embit expects ${COMMIT}"

grep -Eq "^sha256[[:space:]]+${SHA256}[[:space:]]+secp256k1-${VERSION}\.tar\.gz$" "${HASH_FILE}" \
	|| fail "${HASH_FILE} has no sha256 line for secp256k1-${VERSION}.tar.gz matching embit's ${SHA256}"

echo "check-secp256k1-pin: OK (${REPO} ${COMMIT})"
