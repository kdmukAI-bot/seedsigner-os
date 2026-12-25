################################################################################
#
# python-embit
#
################################################################################

# SeedSigner's fork of embit 0.8.2: branch seedsigner-0.8.2 of
# kdmukAI-bot/embit. It has no pure-Python secp256k1 fallback and ships no
# binaries; the secp256k1 package builds the library.
PYTHON_EMBIT_VERSION = 27870fa7891a62bca236c67f84f966691c3f3d78
PYTHON_EMBIT_SITE = $(call github,kdmukAI-bot,embit,$(PYTHON_EMBIT_VERSION))
PYTHON_EMBIT_LICENSE = MIT
PYTHON_EMBIT_LICENSE_FILES = LICENSE
PYTHON_EMBIT_SETUP_TYPE = setuptools
PYTHON_EMBIT_DEPENDENCIES = secp256k1

# embit pins its build tools exactly (setuptools==80.9.0, wheel==0.47.0) for
# its own releases. Buildroot provides its own versions of both.
PYTHON_EMBIT_BUILD_OPTS = --skip-dependency-check

# The fork's secp256k1/sources.mk names the libsecp256k1 commit that its
# bindings need, with the sha256 of that commit's archive. Stop the build if the
# secp256k1 package builds anything else.
define PYTHON_EMBIT_CHECK_SECP256K1_PIN
	$(PYTHON_EMBIT_PKGDIR)/check-secp256k1-pin.sh \
		$(@D)/secp256k1/sources.mk \
		"$(SECP256K1_SITE)" \
		$(SECP256K1_VERSION) \
		$(SECP256K1_PKGDIR)/secp256k1.hash
endef
PYTHON_EMBIT_POST_EXTRACT_HOOKS += PYTHON_EMBIT_CHECK_SECP256K1_PIN

# embit's ctypes loader asks ctypes.util.find_library for a system library. On
# the image that finds nothing, because find_library needs ldconfig's cache,
# gcc, or ld.
# The loader also tries embit/util/prebuilt/libsecp256k1.so, so link the
# library there.
define PYTHON_EMBIT_LINK_SECP256K1
	mkdir -p $(TARGET_DIR)/usr/lib/python$(PYTHON3_VERSION_MAJOR)/site-packages/embit/util/prebuilt
	ln -sf /usr/lib/libsecp256k1.so.0 \
		$(TARGET_DIR)/usr/lib/python$(PYTHON3_VERSION_MAJOR)/site-packages/embit/util/prebuilt/libsecp256k1.so
endef
PYTHON_EMBIT_POST_INSTALL_TARGET_HOOKS += PYTHON_EMBIT_LINK_SECP256K1

$(eval $(python-package))
