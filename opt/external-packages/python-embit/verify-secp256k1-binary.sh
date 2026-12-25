#!/bin/sh
#
# embit's secp256k1 must be the libsecp256k1 that the secp256k1 package built
# from source, and there must be no trace of the pure python secp256k1 fallback.
#
# Two things can go wrong, and they are not equally visible:
#
#   - libsecp256k1 is missing or unusable. embit raises at import and the app
#     never starts. Loud, but much better caught at build time than on first
#     boot. Checks 2-5.
#
#   - The pure python fallback is back in the image. Now if the library ever
#     fails to load, embit no longer raises -- it quietly signs with python
#     instead, on a device that looks and behaves like a working one. Check 1.
#
# The embit that python-embit.mk pins, SeedSigner's fork of 0.8.2, has no
# fallback and ships no binaries. python-embit.mk links the secp256k1 package's
# /usr/lib/libsecp256k1.so.0 into embit/util/prebuilt/libsecp256k1.so, where
# embit's loader finds it. Checks 3-5 describe that layout. An embit bump that
# changes the layout will trip them rather than pass quietly, and that is the
# intended behavior: bumping embit here is a rare and deliberate act, so the
# build stopping is how it earns the attention it deserves.
#
# Usage: verify-secp256k1-binary.sh <target-dir>
#
# Called at the end of each board's post-build.sh -- the last thing to touch the
# target tree.

set -u
set -e

TARGET_DIR="${1:?usage: verify-secp256k1-binary.sh <target-dir>}"

fail() {
	echo "ERROR: verify-secp256k1-binary: $1" >&2
	exit 1
}

# usr/lib/python3 and python3.10 are symlinks to python3.12, so resolve to the
# one physical tree rather than globbing (which would report each file 3x).
UTIL_DIR="$(cd "${TARGET_DIR}/usr/lib/python3/site-packages/embit/util" 2>/dev/null && pwd -P)" \
	|| fail "embit is not installed under ${TARGET_DIR}/usr/lib/python3/site-packages"

# 1. The pure-Python implementation must not be installed, as source or bytecode.
#    Scanning the whole tree rather than the known path also catches a stray copy
#    left anywhere else in the image. The glob deliberately covers every form the
#    module could take: py_secp256k1.py, the flat py_secp256k1.pyc that
#    site-packages ships, and the py_secp256k1.cpython-312.pyc that a __pycache__
#    directory would hold.
#
#    Two separate failures, in this order:
#      a) the sweep itself did not finish (find exited non-zero, e.g. a directory
#         it could not read), so part of the tree went unexamined and a clean
#         result would only mean "did not look there";
#      b) the sweep finished and turned something up.
#    (a) has to be ruled out first: an empty result from a find that died reads
#    exactly like an empty result from a find that found nothing.
if ! STRAYS="$(find "${TARGET_DIR}" -name 'py_secp256k1.*')"; then
	fail "could not scan ${TARGET_DIR} for the pure-Python fallback -- see find's errors above. The scan did not cover the whole tree, so the python secp256k1 fallback's absence is unproven and the build stops here."
fi
if [ -n "${STRAYS}" ]; then
	fail "pure-Python secp256k1 fallback is present in the image:
${STRAYS}"
fi

# 2. The ctypes bindings and the module that selects them must both survive the
#    .py/.pyc sweeps. Release images ship .pyc only; dev images ship both.
for mod in secp256k1 ctypes_secp256k1; do
	[ -f "${UTIL_DIR}/${mod}.pyc" ] || [ -f "${UTIL_DIR}/${mod}.py" ] \
		|| fail "embit/util/${mod} is missing -- embit cannot bind to libsecp256k1"
done

# 3. prebuilt/ must hold exactly one entry: the link python-embit.mk installs,
#    pointing at the library the secp256k1 package built. Any binary here would
#    be one that SeedSigner OS didn't build.
#    Same two-part shape as check 1: the scan must complete before an empty
#    result can be read as "nothing extra".
LINK="${UTIL_DIR}/prebuilt/libsecp256k1.so"
[ -L "${LINK}" ] \
	|| fail "embit/util/prebuilt/libsecp256k1.so is missing or not a symlink; python-embit.mk's PYTHON_EMBIT_LINK_SECP256K1 installs it"
[ "$(readlink "${LINK}")" = "/usr/lib/libsecp256k1.so.0" ] \
	|| fail "embit/util/prebuilt/libsecp256k1.so points at $(readlink "${LINK}"), not /usr/lib/libsecp256k1.so.0"
if ! EXTRA="$(find "${UTIL_DIR}/prebuilt" -mindepth 1 ! -path "${LINK}")"; then
	fail "could not scan ${UTIL_DIR}/prebuilt -- see find's errors above"
fi
if [ -n "${EXTRA}" ]; then
	fail "unexpected files in embit/util/prebuilt:
${EXTRA}"
fi

# 4. The link's target must exist in the image.
LIB="$(readlink -f "${TARGET_DIR}/usr/lib/libsecp256k1.so.0")" \
	|| fail "could not resolve ${TARGET_DIR}/usr/lib/libsecp256k1.so.0"
case "${LIB}" in
	"$(cd "${TARGET_DIR}" && pwd -P)"/*) ;;
	*) fail "/usr/lib/libsecp256k1.so.0 resolves outside the target tree: ${LIB}" ;;
esac
[ -f "${LIB}" ] || fail "/usr/lib/libsecp256k1.so.0 is missing; is BR2_PACKAGE_SECP256K1 enabled?"

# 5. The library must export the functions of every module embit uses. embit's
#    loader hides a wrapper whose C function is missing, so a library built
#    without a module would load, and the feature would fail only when used.
READELF="$(ls "${HOST_DIR:?HOST_DIR is not set}"/bin/*-readelf 2>/dev/null | head -n 1)"
[ -n "${READELF}" ] || fail "no readelf in ${HOST_DIR}/bin"
EXPORTS="$("${READELF}" --dyn-syms -W "${LIB}" | awk '$5 == "GLOBAL" && $7 != "UND" { print $8 }')" \
	|| fail "could not read the symbols of ${LIB}"
for sym in \
	secp256k1_ecdsa_sign \
	secp256k1_ecdsa_recover \
	secp256k1_ecdh \
	secp256k1_keypair_create \
	secp256k1_xonly_pubkey_from_pubkey \
	secp256k1_schnorrsig_sign \
	secp256k1_schnorrsig_verify; do
	echo "${EXPORTS}" | grep -qx "${sym}" \
		|| fail "${LIB} does not export ${sym}; check SECP256K1_CONF_OPTS in secp256k1.mk"
done

echo "verify-secp256k1-binary: OK (libsecp256k1 from the secp256k1 package, no Python fallback)"
