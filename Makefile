# Inspector Xcode build and jailbreak Debian packaging (roothide + rootless)

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

ROOT_DIR            := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
PROJECT             := $(ROOT_DIR)/Inspector.xcodeproj
SCHEME              := Inspector
CONFIGURATION       ?= Release
DERIVED_DATA        ?= /private/tmp/inspector-deriveddata
APP_BUNDLE          := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)-iphoneos/Inspector.app
DAEMON_BINARY       := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)-iphoneos/inspectord
CLI_BINARY          := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)-iphoneos/inspector
PACKAGE_ID          ?= wiki.qaq.inspector
PROJECT_OBJECT_VERSION := 77

# FLAVOR selects the jailbreak layout the .deb is built for:
#   roothide - files ship at rootful paths; roothide's dpkg relocates them into
#              the randomized bootstrap root. Architecture iphoneos-arm64e.
#   rootless - files ship under /var/jb, the fixed rootless prefix (Dopamine,
#              palera1n rootless, ...). Architecture iphoneos-arm64.
# The Mach-O slices are identical for both; only the layout differs.
FLAVOR              ?= roothide
ifeq ($(FLAVOR),roothide)
INSTALL_PREFIX      :=
DEFAULT_ARCHITECTURE := iphoneos-arm64e
else ifeq ($(FLAVOR),rootless)
INSTALL_PREFIX      := /var/jb
DEFAULT_ARCHITECTURE := iphoneos-arm64
else
$(error FLAVOR must be roothide or rootless, got '$(FLAVOR)')
endif
PACKAGE_ARCHITECTURE ?= $(DEFAULT_ARCHITECTURE)
CONFIG_DIR          := $(ROOT_DIR)/Configuration
VERSION_CONFIG      := $(CONFIG_DIR)/Version.xcconfig
BASE_CONFIG         := $(CONFIG_DIR)/Base.xcconfig
xcconfig_setting     = $(strip $(shell awk -F= '$$1 ~ /^[[:space:]]*$(1)[[:space:]]*$$/ { gsub(/[[:space:]]/, "", $$2); print $$2; exit }' "$(VERSION_CONFIG)"))
base_xcconfig_setting = $(strip $(shell awk -F= '$$1 ~ /^[[:space:]]*$(1)[[:space:]]*$$/ { gsub(/[[:space:]]/, "", $$2); print $$2; exit }' "$(BASE_CONFIG)"))
APP_VERSION         := $(call xcconfig_setting,MARKETING_VERSION)
BUILD_NUMBER        := $(call xcconfig_setting,CURRENT_PROJECT_VERSION)
MINIMUM_IOS_VERSION := $(call base_xcconfig_setting,IPHONEOS_DEPLOYMENT_TARGET)
DEB_OUTPUT          ?= $(ROOT_DIR)/build/Packages/$(PACKAGE_ID)_$(APP_VERSION)_$(PACKAGE_ARCHITECTURE).deb

XCODEBUILD_WRAPPER  := $(ROOT_DIR)/Scripts/run-xcodebuild.sh
DEB_PACKAGER        := $(ROOT_DIR)/Scripts/package-deb.sh
VERSION_APPLIER     := $(ROOT_DIR)/Scripts/apply-version.sh
DEB_VERIFIER        := $(ROOT_DIR)/Scripts/verify-deb.sh
ACCESSIBILITY_GATE  := $(ROOT_DIR)/Scripts/check-accessibility.py
STALE_STRINGS_GATE  := $(ROOT_DIR)/Scripts/check-stale-strings.py
INVARIANTS_GATE     := $(ROOT_DIR)/Scripts/check-repo-invariants.py
FLOOR_AUDIT         := $(ROOT_DIR)/Scripts/audit-ios-floor.sh
# Everything the Inspector app target compiles, which is where UIKit views
# live. The daemon and the CLI have no views, and the harnesses are not shipped.
APP_SOURCE_ROOTS    := "$(ROOT_DIR)/Inspector" "$(ROOT_DIR)/Shared" "$(ROOT_DIR)/InspectorClient"
CONTROL_TEMPLATE    := $(ROOT_DIR)/Packaging/DEBIAN/control
ENTITLEMENTS        := $(ROOT_DIR)/Packaging/Inspector.entitlements
DAEMON_ENTITLEMENTS := $(ROOT_DIR)/Packaging/Inspectord.entitlements
CLI_ENTITLEMENTS    := $(ROOT_DIR)/Packaging/InspectorCLI.entitlements
LAUNCH_DAEMON       := $(ROOT_DIR)/Packaging/wiki.qaq.inspectord.plist

XCODEBUILD := $(XCODEBUILD_WRAPPER) \
	-project "$(PROJECT)" \
	-derivedDataPath "$(DERIVED_DATA)" \
	-skipMacroValidation \
	-skipPackagePluginValidation \
	CODE_SIGNING_ALLOWED=NO \
	CODE_SIGNING_REQUIRED=NO \
	CODE_SIGN_IDENTITY="" \
	ARCHS=arm64 \
	ONLY_ACTIVE_ARCH=YES \
	ENABLE_DEBUG_DYLIB=NO

ifeq ($(APP_VERSION),)
$(error MARKETING_VERSION is missing from Configuration/Version.xcconfig)
endif
ifeq ($(BUILD_NUMBER),)
$(error CURRENT_PROJECT_VERSION is missing from Configuration/Version.xcconfig)
endif

.PHONY: all help print-version print-build-number print-deb-path print-flavor set-version bump-build check harness build deb deb-roothide deb-rootless deb-all clean

all: deb-all

help:
	@echo "Inspector:"
	@echo "  build       Build the unsigned Inspector.app for iPhoneOS"
	@echo "  deb         Build, ad-hoc sign, and package the .deb for FLAVOR (default roothide)"
	@echo "  deb-all     Package both the roothide and the rootless .deb"
	@echo "  check       Validate the Xcode project and packaging inputs"
	@echo "  harness     Run the shared data-layer tests on macOS"
	@echo "  set-version Write VERSION=x.y.z [BUILD=n] into Configuration/Version.xcconfig"
	@echo "  clean       Remove Inspector derived data and generated packages"

print-version:
	@echo "$(APP_VERSION)"

print-build-number:
	@echo "$(BUILD_NUMBER)"

print-deb-path:
	@echo "$(DEB_OUTPUT)"

print-flavor:
	@echo "$(FLAVOR)"

set-version:
	@test -n "$(VERSION)" || { echo "usage: make set-version VERSION=1.2.3 [BUILD=42]" >&2; exit 64; }
	@"$(VERSION_APPLIER)" "$(VERSION)" $(BUILD)

# Every build gets its own number, so a device can say which build it runs.
# CI is exempt: the workflow pins the build number to its run number, and a
# bump there would ship an artifact that disagrees with the tag.
bump-build:
	@if [ -n "$${CI:-}" ]; then echo "==> CI: keeping build $(BUILD_NUMBER)"; else \
		"$(VERSION_APPLIER)" "$(APP_VERSION)" $$(( $(BUILD_NUMBER) + 1 )) >/dev/null; \
		echo "==> build $$(( $(BUILD_NUMBER) + 1 ))"; fi

check:
	@command -v xcodebuild >/dev/null || { echo "error: xcodebuild is required" >&2; exit 69; }
	@command -v ldid >/dev/null || { echo "error: ldid is required" >&2; exit 69; }
	@command -v dpkg-deb >/dev/null || { echo "error: dpkg-deb is required" >&2; exit 69; }
	@test -d "$(PROJECT)" || { echo "error: Inspector.xcodeproj is missing" >&2; exit 66; }
	@"$(ROOT_DIR)/Scripts/check-gpu-entitlements.py" "$(ROOT_DIR)/Packaging/Inspector.entitlements"
	@"$(ROOT_DIR)/Scripts/check-launchd-paths.py" "$(LAUNCH_DAEMON)" --substituted-by "$(ROOT_DIR)/Scripts/package-deb.sh"
	@test -f "$(CONTROL_TEMPLATE)" || { echo "error: Debian control template is missing" >&2; exit 66; }
	@test -x "$(DEB_PACKAGER)" || { echo "error: package-deb.sh is not executable" >&2; exit 66; }
	@test -x "$(VERSION_APPLIER)" || { echo "error: apply-version.sh is not executable" >&2; exit 66; }
	@test -x "$(DEB_VERIFIER)" || { echo "error: verify-deb.sh is not executable" >&2; exit 66; }
	@test -x "$(ACCESSIBILITY_GATE)" || { echo "error: check-accessibility.py is not executable" >&2; exit 66; }
	@test -x "$(FLOOR_AUDIT)" || { echo "error: audit-ios-floor.sh is not executable" >&2; exit 66; }
	@for xcconfig in Version Base Development Release; do \
		test -f "$(CONFIG_DIR)/$$xcconfig.xcconfig" || { echo "error: Configuration/$$xcconfig.xcconfig is missing" >&2; exit 66; }; \
	done
	@[[ "$(APP_VERSION)" =~ ^[0-9]+\.[0-9]+\.[0-9]+$$ ]] || { echo "error: MARKETING_VERSION must look like 1.2.3, got '$(APP_VERSION)'" >&2; exit 65; }
	@[[ "$(BUILD_NUMBER)" =~ ^[0-9]+$$ ]] || { echo "error: CURRENT_PROJECT_VERSION must be an integer, got '$(BUILD_NUMBER)'" >&2; exit 65; }
	@[[ "$(MINIMUM_IOS_VERSION)" =~ ^[0-9]+\.[0-9]+$$ ]] || { echo "error: IPHONEOS_DEPLOYMENT_TARGET must look like 15.0, got '$(MINIMUM_IOS_VERSION)'" >&2; exit 65; }
	@grep -qE '(MARKETING_VERSION|CURRENT_PROJECT_VERSION) =' "$(PROJECT)/project.pbxproj" \
		&& { echo "error: versions must live in Configuration/Version.xcconfig, not project.pbxproj" >&2; exit 65; } || true
	@grep -q 'IPHONEOS_DEPLOYMENT_TARGET' "$(PROJECT)/project.pbxproj" \
		&& { echo "error: deployment target must live in Configuration/Base.xcconfig, not project.pbxproj" >&2; exit 65; } || true
	@grep -Fq "Depends: firmware (>= $(MINIMUM_IOS_VERSION))" "$(CONTROL_TEMPLATE)" \
		|| { echo "error: Debian firmware dependency must match iOS $(MINIMUM_IOS_VERSION)" >&2; exit 65; }
	@objver="$$(sed -n 's/^[[:space:]]*objectVersion = \([0-9]*\);.*/\1/p' "$(PROJECT)/project.pbxproj")"; \
		[[ "$$objver" == "$(PROJECT_OBJECT_VERSION)" ]] || { echo "error: project.pbxproj objectVersion must stay $(PROJECT_OBJECT_VERSION) so Xcode 16+ and the CI runner can read it, got '$$objver' (newer Xcode rewrites it on save)" >&2; exit 65; }
	@if (( $${MINIMUM_IOS_MAJOR:-$$(cut -d. -f1 <<<"$(MINIMUM_IOS_VERSION)")} < 16 )); then \
		hits="$$(grep -rnE 'XPC_(TYPE|ERROR)_[A-Z]|XPC_ARRAY_APPEND' --include='*.swift' "$(ROOT_DIR)" || true)"; \
		if [[ -n "$$hits" ]]; then \
			echo "error: XPC SDK macros named in Swift link libswiftXPC.dylib, which iOS $(MINIMUM_IOS_VERSION) does not have; use InspectorXPC (Shared/InspectorXPC.swift):" >&2; \
			echo "$$hits" >&2; exit 65; \
		fi; \
	fi
	@"$(ACCESSIBILITY_GATE)" $(APP_SOURCE_ROOTS)
	@# Every key here is `manual` on purpose: Xcode cannot extract through the
	@# `String(localized:)` shim, so nothing is extracted and nothing
	@# should ever be reaped. A `stale` marker therefore means Xcode wrote one
	@# during a build, into a file too large to read, and it would ride into a
	@# commit as one green line. Fix it with Scripts/prune-xcstrings.py.
	@test -x "$(STALE_STRINGS_GATE)" || { echo "error: check-stale-strings.py is not executable" >&2; exit 66; }
	@"$(STALE_STRINGS_GATE)" "$(ROOT_DIR)/Inspector"
	@test -x "$(INVARIANTS_GATE)" || { echo "error: check-repo-invariants.py is not executable" >&2; exit 66; }
	@"$(INVARIANTS_GATE)" "$(ROOT_DIR)"
	@plutil -lint "$(ENTITLEMENTS)"
	@plutil -lint "$(DAEMON_ENTITLEMENTS)" "$(CLI_ENTITLEMENTS)" "$(LAUNCH_DAEMON)"
	@for hook in postinst prerm postrm; do \
		sh -n "$(ROOT_DIR)/Packaging/DEBIAN/$$hook"; \
		grep -nE '[A-Za-z0-9_@]2>' "$(ROOT_DIR)/Packaging/DEBIAN/$$hook" \
			&& { echo "error: $$hook has a word glued to a redirect" >&2; exit 65; } || true; \
		grep -q 'uicache' "$(ROOT_DIR)/Packaging/DEBIAN/$$hook" \
			&& { echo "error: $$hook must not call uicache; uikittools triggers register the app" >&2; exit 65; } || true; \
		grep -nE '^[^#]*launchctl' "$(ROOT_DIR)/Packaging/DEBIAN/$$hook" \
			&& { echo "error: $$hook must go through icli; the package does not depend on launchctl" >&2; exit 65; } || true; \
	done
	@targets="$$(xcodebuild -project "$(PROJECT)" -list)"; \
	grep -F "Inspectord" <<<"$$targets" >/dev/null; \
	grep -F "InspectorCLI" <<<"$$targets" >/dev/null; \
	grep -F "Inspector" <<<"$$targets" >/dev/null

harness:
	@harness_bin="$$(mktemp /tmp/inspector-harness.XXXXXX)"; \
	trap 'rm -f "$$harness_bin"' EXIT; \
	xcrun --sdk macosx swiftc -swift-version 5 -I "$(ROOT_DIR)/CInspectorXPC" "$(ROOT_DIR)"/Shared/*.swift "$(ROOT_DIR)/Tests/DataLayerHarness.swift" -o "$$harness_bin"; \
	"$$harness_bin"
	@harness_bin="$$(mktemp /tmp/inspector-scene-harness.XXXXXX)"; \
	trap 'rm -f "$$harness_bin"' EXIT; \
	xcrun --sdk macosx swiftc -swift-version 5 "$(ROOT_DIR)/Inspector/SceneRestorationReset.swift" "$(ROOT_DIR)/Tests/SceneRestorationHarness.swift" -o "$$harness_bin"; \
	"$$harness_bin"
	@harness_bin="$$(mktemp /tmp/inspector-loading-harness.XXXXXX)"; \
	trap 'rm -f "$$harness_bin"' EXIT; \
	xcrun --sdk macosx swiftc -swift-version 5 "$(ROOT_DIR)/Inspector/DelayedLoadingIndicator.swift" "$(ROOT_DIR)/Tests/DelayedLoadingHarness.swift" -o "$$harness_bin"; \
	"$$harness_bin"
	@harness_bin="$$(mktemp /tmp/inspector-mirror-harness.XXXXXX)"; \
	trap 'rm -f "$$harness_bin"' EXIT; \
	xcrun --sdk macosx swiftc -swift-version 5 "$(ROOT_DIR)/Inspectord/ContainerMirrorVerifier.swift" "$(ROOT_DIR)/Tests/ContainerMirrorHarness.swift" -o "$$harness_bin"; \
	"$$harness_bin"

build: check harness bump-build
	XCBUILD_LABEL=build-ios $(XCODEBUILD) \
		-configuration "$(CONFIGURATION)" \
		-scheme "$(SCHEME)" \
		-destination "generic/platform=iOS" \
		build

# A clean build says nothing about the floor: a library, a build version or a
# Swift runtime symbol newer than iOS $(MINIMUM_IOS_VERSION) kills the app in
# dyld before `main`, and nothing warns. Nothing is packaged until every
# binary that ships passes; verify-deb.sh audits the payload again.
deb: build
	"$(FLOOR_AUDIT)" "$(MINIMUM_IOS_VERSION)" \
		"$(APP_BUNDLE)" \
		"$(DAEMON_BINARY)" \
		"$(CLI_BINARY)"
	"$(DEB_PACKAGER)" \
		"$(APP_BUNDLE)" \
		"$(DAEMON_BINARY)" \
		"$(CLI_BINARY)" \
		"$(CONTROL_TEMPLATE)" \
		"$(ENTITLEMENTS)" \
		"$(DAEMON_ENTITLEMENTS)" \
		"$(CLI_ENTITLEMENTS)" \
		"$(LAUNCH_DAEMON)" \
		"$(DEB_OUTPUT)" \
		"$(PACKAGE_ID)" \
		"$(APP_VERSION)" \
		"$(PACKAGE_ARCHITECTURE)" \
		"$(FLAVOR)" \
		"$(INSTALL_PREFIX)"
	"$(DEB_VERIFIER)" \
		"$(DEB_OUTPUT)" \
		"$(PACKAGE_ID)" \
		"$(APP_VERSION)" \
		"$(PACKAGE_ARCHITECTURE)" \
		"$(INSTALL_PREFIX)"

deb-roothide:
	@$(MAKE) --no-print-directory deb FLAVOR=roothide

deb-rootless:
	@$(MAKE) --no-print-directory deb FLAVOR=rootless

deb-all: deb-roothide deb-rootless

clean:
	rm -rf "$(DERIVED_DATA)"
	rm -rf "$(ROOT_DIR)/build/Packages"
