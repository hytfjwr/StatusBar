.PHONY: build release clean run-dev run-app bundle test set-version package install-cli uninstall-cli setup lint format format-check

APP_NAME = StatusBar
APP_BUNDLE = $(APP_NAME).app
DEBUG_BUNDLE = .build/debug/$(APP_BUNDLE)
CLI_NAME = sbar
# Signing identifier of the bundled sbar, fixed so a code requirement can name it (the app's IPC peer
# check does). Without it, codesign uses the file name, "sbar", as releases up to v0.20.4 did.
CLI_IDENTIFIER = io.github.hytfjwr.StatusBar.sbar
CLI_INSTALL_DIR = /opt/homebrew/bin

# Code signing identity. "-" signs ad hoc. macOS keys privacy permissions to the
# signature, so a stable identity (the self-signed release certificate, given by
# name or SHA-1) keeps them across rebuilds and updates; ad hoc signing does not.
SIGN_IDENTITY ?= -

# $(call assemble_bundle,<bundle path>,<build dir>): copy the products into a
# bundle and sign it.
#
# Signed inside out, each part on its own (--deep would give every part the app's
# entitlements): the libraries, then sbar, then the app. Executables get the
# hardened runtime. sbar gets no entitlements: it loads no third-party code, so it
# keeps library validation and cannot be made to load a planted library.
define assemble_bundle
	rm -rf $(1)
	mkdir -p $(1)/Contents/MacOS $(1)/Contents/Frameworks $(1)/Contents/Resources
	cp $(2)/$(APP_NAME) $(2)/$(CLI_NAME) $(1)/Contents/MacOS/
	cp $(2)/libStatusBarKit.dylib $(1)/Contents/Frameworks/
	cp Resources/Info.plist $(1)/Contents/
	for lib in $(1)/Contents/Frameworks/*; do codesign --force -s "$(SIGN_IDENTITY)" "$$lib" || exit 1; done
	codesign --force --options runtime --identifier $(CLI_IDENTIFIER) -s "$(SIGN_IDENTITY)" $(1)/Contents/MacOS/$(CLI_NAME)
	codesign --force --options runtime --entitlements StatusBar.entitlements -s "$(SIGN_IDENTITY)" $(1)
endef

build:
	swift build

release:
	swift build -c release

clean:
	swift package clean
	rm -rf $(APP_BUNDLE) $(DEBUG_BUNDLE)

test:
	swift test

run-dev: build
	@-pkill -x $(APP_NAME) 2>/dev/null && sleep 0.5 || true
	$(call assemble_bundle,$(DEBUG_BUNDLE),.build/debug)
	open $(DEBUG_BUNDLE)

run-app: bundle
	@-pkill -x $(APP_NAME) 2>/dev/null && sleep 0.5 || true
	open $(APP_BUNDLE)

bundle: release
	$(call assemble_bundle,$(APP_BUNDLE),.build/release)
	codesign --verify --strict $(APP_BUNDLE)

package: bundle
	rm -f $(APP_NAME).zip
	zip -r $(APP_NAME).zip $(APP_BUNDLE)

# Links the sbar inside the debug bundle rather than copying .build/debug/sbar: the app
# accepts IPC only from the sbar bundled and signed with it (see IPCPeerVerifier.swift).
install-cli:
	@test -x $(DEBUG_BUNDLE)/Contents/MacOS/$(CLI_NAME) || { echo "$(DEBUG_BUNDLE) not found. Run 'make run-dev' first."; exit 1; }
	@echo "Linking $(CLI_NAME) into $(CLI_INSTALL_DIR)..."
	@mkdir -p $(CLI_INSTALL_DIR)
	ln -sf "$(abspath $(DEBUG_BUNDLE))/Contents/MacOS/$(CLI_NAME)" $(CLI_INSTALL_DIR)/$(CLI_NAME)
	@echo "Done. Run '$(CLI_NAME) --help' to get started."

uninstall-cli:
	rm -f $(CLI_INSTALL_DIR)/$(CLI_NAME)
	@echo "Removed $(CLI_NAME) from $(CLI_INSTALL_DIR)"

setup:
	git config core.hooksPath scripts
	@echo "Git hooks configured (scripts/pre-commit)"

lint:
	swift package plugin --allow-writing-to-package-directory swiftlint lint --strict

format:
	swiftformat .

format-check:
	swiftformat --lint .

set-version:
	@if [ -z "$(VERSION)" ]; then echo "Usage: make set-version VERSION=x.y.z"; exit 1; fi
	/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(VERSION)" Resources/Info.plist
	/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(VERSION)" Resources/Info.plist
