################################################################################
#
# secp256k1
#
################################################################################

# embit's ctypes bindings, through 0.8.2, call the libsecp256k1 API of mid-2021,
# which later releases changed. embit 0.8.2 pins secp256k1-zkp at d9560e0. This
# is the bitcoin-core/secp256k1 commit (2021-06-09) that d9560e0 last merged.
SECP256K1_VERSION = 1758a92ffd896af533b142707e9892ea6e15e5db
SECP256K1_SITE = $(call github,bitcoin-core,secp256k1,$(SECP256K1_VERSION))
SECP256K1_LICENSE = MIT
SECP256K1_LICENSE_FILES = COPYING

# The commit's archive has no configure script.
SECP256K1_AUTORECONF = YES

# The modules embit binds. In 2021 the schnorrsig and extrakeys modules still
# needed --enable-experimental.
SECP256K1_CONF_OPTS = \
	--enable-experimental \
	--enable-module-recovery \
	--enable-module-schnorrsig \
	--enable-module-extrakeys \
	--enable-module-ecdh \
	--disable-tests \
	--disable-exhaustive-tests \
	--disable-benchmark

$(eval $(autotools-package))
