# Merged FUD client: FUD protocol (server dials in, PROTOCOL.md v4) plus an
# AirPlay receiver, one app. Branding (name, bundle id, icons) comes from the
# old FUDClient (now FUDClient_v1).
#
# Default build (no TARGET on the command line) is fat, armv7 + arm64, for
# jailbroken devices: the armv7 slice targets iOS 5.1, the arm64 slice 7.0
# (arm64 did not exist before iOS 7). LC_VERSION_MIN is per slice, so one
# package covers both. TARGET carries 9.0 for the link (clang 21 refuses to
# link ARC below iOS 9 - libarclite is gone), CFLAGS lower compilation per
# arch (weak imports), and after-FUD-all patches each slice's
# LC_VERSION_MIN_IPHONEOS back down.
# LC_VERSION_MIN_IPHONEOS back down.
# Only fat packages exist: make deb and make ipa are the same binary wrapped
# two ways (deb = iOS 5+ via /Applications, ipa = iOS 8+ via the container).
ifeq ($(origin TARGET),undefined)
TARGET := iphone:clang:11.4:9.0
FUD_LEGACY := 1
endif
ARCHS = armv7 arm64
INSTALL_TARGET_PROCESSES = FUD

# Build caches live in ../build/client, not in the checkout (dist/ at the
# repo root holds only the final artifacts).
export THEOS_BUILD_DIR := ../build/client
export _THEOS_RELATIVE_DATA_DIR := ../build/client/.theos

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = FUD

AIRPLAY_C_FILES = \
	AirPlay/lib/crypto.c \
	AirPlay/lib/pairing.c \
	AirPlay/lib/raop.c \
	AirPlay/lib/raop_rtp.c \
	AirPlay/lib/raop_rtp_mirror.c \
	AirPlay/lib/raop_ntp.c \
	AirPlay/lib/raop_event.c \
	AirPlay/lib/raop_buffer.c \
	AirPlay/lib/httpd.c \
	AirPlay/lib/http_request.c \
	AirPlay/lib/http_response.c \
	AirPlay/lib/dnssd.c \
	AirPlay/lib/mdnsd/mdnsd.c \
	AirPlay/lib/mdnsd/dnssd_mdnsd.c \
	AirPlay/lib/logger.c \
	AirPlay/lib/netutils.c \
	AirPlay/lib/utils.c \
	AirPlay/lib/byteutils.c \
	AirPlay/lib/mirror_buffer.c \
	AirPlay/lib/fairplay_playfair.c \
	AirPlay/lib/srp.c \
	AirPlay/lib/compat.c \
	AirPlay/lib/airplay_video.c \
	AirPlay/lib/playfair/playfair.c \
	AirPlay/lib/playfair/hand_garble.c \
	AirPlay/lib/playfair/modified_md5.c \
	AirPlay/lib/playfair/omg_hax.c \
	AirPlay/lib/playfair/sap_hash.c \
	AirPlay/lib/llhttp/api.c \
	AirPlay/lib/llhttp/http.c \
	AirPlay/lib/llhttp/llhttp.c

FUD_FILES = main.m \
	App/AppDelegate.m \
	AirPlay/AirPlayServer.m \
	AirPlay/AirPlayStateMachine.m \
	AirPlay/AirPlayViewController.m \
	Audio/AirPlayAudioPlayer.m \
	Auth/AuthManager.m \
	Codec/VideoDecoder.m \
	Codec/AVCDecoder.m \
	Codec/HEVCDecoder.m \
	Codec/FragmentAssembler.m \
	Codec/VTShim.m \
	Discovery/ClientAnnouncer.m \
	Rendering/FrameRenderer.m \
	Rendering/GLVideoView.m \
	Streaming/StreamingSession.m \
	Streaming/ConnectionInfo.m \
	Streaming/StreamingStats.m \
	Transport/TCPControlTransport.m \
	Transport/TCPControlListener.m \
	Transport/UDPDataTransport.m \
	Utils/FileLogger.m \
	Utils/SysStats.m \
	$(AIRPLAY_C_FILES)

FUD_FRAMEWORKS = UIKit CoreGraphics AVFoundation VideoToolbox CoreMedia CoreVideo QuartzCore AudioToolbox OpenGLES
FUD_CFLAGS = -fobjc-arc -IAirPlay -IAirPlay/lib -IAirPlay/lib/mdnsd -IAirPlay/include \
	-IApp -ICodec -IRendering -IUtils -IAudio -IAuth -IDiscovery -IStreaming -ITransport \
	-Wno-deprecated-declarations -Wno-incompatible-pointer-types \
	-Wno-gnu-folding-constant -Wno-unused-variable -Wno-sometimes-uninitialized \
	-Wno-unused-function \
	-DHAVE_OPENSSL=1 -DUSE_MDNS=1 -DNDEBUG
ifdef FUD_LEGACY
# Per-arch floor: 5.1 for armv7, 7.0 for arm64 (the first iOS with arm64).
# Evaluated per arch - Theos re-reads this Makefile with THEOS_CURRENT_ARCH
# set for each slice.
FUD_MIN_armv7 := 5.1
FUD_MIN_arm64 := 7.0
FUD_CFLAGS += -miphoneos-version-min=$(FUD_MIN_$(THEOS_CURRENT_ARCH))
endif

# Link with device libraries - architecture-specific.
# OpenSSL and fdk-aac are linked statically (direct .a paths), libplist is a
# bundled dylib copied into Frameworks/ at packaging.
FUD_LDFLAGS = -Wl,-rpath,@executable_path/Frameworks -Wl,-no_data_const
ifeq ($(THEOS_CURRENT_ARCH),armv7)
	FUD_LDFLAGS += libs/armv7/libssl.a libs/armv7/libcrypto.a libs/armv7/libfdk-aac.a -lc++ -Llibs/armv7 -lplist.3
	FUD_CFLAGS += -Ilibs/armv7/include -Ilibs/fdk-include -marm
else ifeq ($(THEOS_CURRENT_ARCH),arm64)
	FUD_LDFLAGS += libs/arm64/libssl.a libs/arm64/libcrypto.a libs/arm64/libfdk-aac.a -lc++ -Llibs/arm64 -lplist-2.0.3
	FUD_CFLAGS += -Ilibs/arm64/include -Ilibs/fdk-include -DPLIST_210=1
endif

ADDITIONAL_OBJCFLAGS = -Wno-deprecated-module-dot-map

include $(THEOS_MAKE_PATH)/application.mk

# Bundle the plist dylib per slice and patch every min-version command back
# down: each arch links its own libplist build (libplist.3 on armv7,
# libplist-2.0.3 on arm64), so Frameworks/ carries both and each slice finds
# its own by install name.
ifdef FUD_LEGACY
after-FUD-all::
	mkdir -p $(THEOS_OBJ_DIR)/FUD.app/Frameworks
ifneq ($(filter armv7,$(ARCHS)),)
	cp libs/armv7/libplist.3.dylib $(THEOS_OBJ_DIR)/FUD.app/Frameworks/
	install_name_tool -id @rpath/libplist.3.dylib $(THEOS_OBJ_DIR)/FUD.app/Frameworks/libplist.3.dylib
	install_name_tool -change /usr/lib/libplist.3.dylib @rpath/libplist.3.dylib $(THEOS_OBJ_DIR)/FUD.app/FUD
	python3 tools/patch_min_version.py $(THEOS_OBJ_DIR)/FUD.app/Frameworks/libplist.3.dylib 5.1 --if-present
	ldid -S $(THEOS_OBJ_DIR)/FUD.app/Frameworks/libplist.3.dylib
endif
ifneq ($(filter arm64,$(ARCHS)),)
	cp libs/arm64/libplist-2.0.3.dylib $(THEOS_OBJ_DIR)/FUD.app/Frameworks/
	install_name_tool -id @rpath/libplist-2.0.3.dylib $(THEOS_OBJ_DIR)/FUD.app/Frameworks/libplist-2.0.3.dylib
	install_name_tool -change /usr/lib/libplist-2.0.3.dylib @rpath/libplist-2.0.3.dylib $(THEOS_OBJ_DIR)/FUD.app/FUD
	python3 tools/patch_min_version.py $(THEOS_OBJ_DIR)/FUD.app/Frameworks/libplist-2.0.3.dylib 7.0 --if-present
	ldid -S $(THEOS_OBJ_DIR)/FUD.app/Frameworks/libplist-2.0.3.dylib
endif
	python3 tools/patch_min_version.py $(THEOS_OBJ_DIR)/FUD.app/FUD 5.1 armv7=5.1 arm64=7.0
	ldid -S $(THEOS_OBJ_DIR)/FUD.app/FUD
endif

# IPA packaging. The default (fat) build produced a complete signed .app in
# THEOS_OBJ_DIR, including Frameworks/ with both libplist dylibs and the rpath
# rewrites - the after-FUD-all hook did that. Here we only wrap Payload/.
ipa: clean
	@echo "==> Building (fat armv7+arm64, legacy min-version trick)..."
	@$(MAKE)
	@$(MAKE) -s _ipa-wrap
	@echo "==> IPA created: FUD.ipa (fat armv7+arm64)"

# Jailbreak package: same fat .app wrapped as a .deb installing into
# /Applications (no installd sandbox - the only way to get HW video decode
# on iOS 6, where the container profile forbids AppleVXD390).
deb:
	@$(MAKE) clean
	@echo "==> Building .deb (fat armv7+arm64)..."
	@$(MAKE)
	@$(MAKE) package
	@echo "==> DEB created in $(THEOS_PACKAGE_DIR)"

_ipa-wrap:
	@rm -rf $(THEOS_BUILD_DIR)/ipa-staging
	@mkdir -p $(THEOS_BUILD_DIR)/ipa-staging/Payload
	@cp -r $(THEOS_OBJ_DIR)/FUD.app $(THEOS_BUILD_DIR)/ipa-staging/Payload/
	@cd $(THEOS_BUILD_DIR)/ipa-staging && zip -qry FUD.ipa Payload
	@mv $(THEOS_BUILD_DIR)/ipa-staging/FUD.ipa ./
	@rm -rf $(THEOS_BUILD_DIR)/ipa-staging

.PHONY: ipa deb _ipa-wrap
