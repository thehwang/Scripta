APP=Scripta
ENTITLEMENTS=Scripta.entitlements
INSTALL_DIR=/Applications
CERT_NAME=Scripta Dev
DEV_BUNDLE=build/$(APP).app
WHISPER_DIR=vendor/whisper.cpp
WHISPER_BUILD=$(WHISPER_DIR)/build-static
WHISPER_LIB=Sources/CWhisper/lib/libwhisper.a

# Meeting suggestions need Foundation Models → Xcode 26+ SDK
ifeq ($(wildcard /Applications/Xcode_26.6.app),/Applications/Xcode_26.6.app)
  DEVELOPER_DIR := /Applications/Xcode_26.6.app/Contents/Developer
else ifneq ($(wildcard /Applications/Xcode_26.app),)
  DEVELOPER_DIR := /Applications/Xcode_26.app/Contents/Developer
else
  DEVELOPER_DIR :=
endif

ifneq ($(DEVELOPER_DIR),)
  SWIFT := DEVELOPER_DIR="$(DEVELOPER_DIR)" \
    SCRIPTA_HAS_TRANSLATION="$(shell DEVELOPER_DIR="$(DEVELOPER_DIR)" scripts/translation-enabled.sh)" \
    SCRIPTA_HAS_FM_SUGGESTIONS="$(shell DEVELOPER_DIR="$(DEVELOPER_DIR)" scripts/suggestions-enabled.sh)" \
    swift
  $(info Using $(DEVELOPER_DIR) for Swift build (Foundation Models enabled))
else
  SWIFT := SCRIPTA_HAS_TRANSLATION="$(shell scripts/translation-enabled.sh)" \
    SCRIPTA_HAS_FM_SUGGESTIONS="$(shell scripts/suggestions-enabled.sh)" \
    swift
  $(info Using default Xcode — meeting suggestions require Xcode 26+)
endif

.PHONY: build run install install-local dev-test setup-cert test clean reset-permissions whisper-lib

whisper-lib: $(WHISPER_LIB)

$(WHISPER_LIB):
	@echo "Building whisper.cpp static library ..."
	@mkdir -p vendor
	@if [ ! -d "$(WHISPER_DIR)" ]; then \
		git clone --depth 1 https://github.com/ggerganov/whisper.cpp.git $(WHISPER_DIR); \
	fi
	@cmake -B $(WHISPER_BUILD) -S $(WHISPER_DIR) \
		-DCMAKE_OSX_ARCHITECTURES="arm64" \
		-DBUILD_SHARED_LIBS=OFF \
		-DGGML_METAL=ON \
		-DWHISPER_COREML=OFF \
		-DWHISPER_BUILD_TESTS=OFF \
		-DWHISPER_BUILD_EXAMPLES=OFF \
		-DCMAKE_BUILD_TYPE=Release 2>&1 | tail -5
	@cmake --build $(WHISPER_BUILD) --config Release -j$$(sysctl -n hw.ncpu) 2>&1 | tail -5
	@mkdir -p Sources/CWhisper/lib Sources/CWhisper/include
	@libtool -static -o $(WHISPER_LIB) \
		$(WHISPER_BUILD)/src/libwhisper.a \
		$(WHISPER_BUILD)/ggml/src/libggml.a \
		$(WHISPER_BUILD)/ggml/src/libggml-base.a \
		$(WHISPER_BUILD)/ggml/src/libggml-cpu.a \
		$(WHISPER_BUILD)/ggml/src/ggml-metal/libggml-metal.a \
		$(WHISPER_BUILD)/ggml/src/ggml-blas/libggml-blas.a 2>/dev/null
	@cp $(WHISPER_DIR)/include/whisper.h Sources/CWhisper/include/
	@cp $(WHISPER_DIR)/ggml/include/ggml.h Sources/CWhisper/include/
	@cp $(WHISPER_DIR)/ggml/include/ggml-cpu.h Sources/CWhisper/include/
	@cp $(WHISPER_DIR)/ggml/include/ggml-backend.h Sources/CWhisper/include/
	@cp $(WHISPER_DIR)/ggml/include/ggml-alloc.h Sources/CWhisper/include/
	@echo "whisper.cpp static library built: $(WHISPER_LIB)"

build: $(WHISPER_LIB)
	$(SWIFT) build

setup-cert:
	@bash scripts/setup-cert.sh

run: setup-cert
	@set -e; \
	echo "Building ..."; \
	$(SWIFT) build 2>&1; \
	BIN_PATH="$$($(SWIFT) build --show-bin-path)"; \
	SRC_BIN="$$BIN_PATH/$(APP)"; \
	CONTENTS_DIR="$(DEV_BUNDLE)/Contents"; \
	MACOS_DIR="$$CONTENTS_DIR/MacOS"; \
	DST_BIN="$$MACOS_DIR/$(APP)"; \
	HASH_FILE="build/.binary_hash"; \
	mkdir -p "$$MACOS_DIR"; \
	NEW_HASH=$$(shasum -a 256 "$$SRC_BIN" | cut -d' ' -f1); \
	OLD_HASH=""; \
	if [ -f "$$HASH_FILE" ]; then OLD_HASH=$$(cat "$$HASH_FILE"); fi; \
	if [ "$$NEW_HASH" != "$$OLD_HASH" ] || ! codesign --verify --deep --strict "$(DEV_BUNDLE)" 2>/dev/null; then \
		echo "Binary changed — copying and signing ..."; \
		cp "$$SRC_BIN" "$$DST_BIN"; \
		cp "Sources/Scripta/Info.plist" "$$CONTENTS_DIR/Info.plist"; \
		mkdir -p "$$CONTENTS_DIR/Resources"; \
		if [ -f "Resources/AppIcon.icns" ]; then \
			cp "Resources/AppIcon.icns" "$$CONTENTS_DIR/Resources/AppIcon.icns"; \
		fi; \
		echo "$$NEW_HASH" > "$$HASH_FILE"; \
		/usr/bin/codesign --force --sign "$(CERT_NAME)" \
			--entitlements $(ENTITLEMENTS) \
			--deep "$(DEV_BUNDLE)"; \
		echo "Signed. TCC may ask for permissions on first launch."; \
	else \
		echo "Binary unchanged — skipping re-sign (TCC permissions preserved)."; \
	fi; \
	echo "Launching $(DEV_BUNDLE) ..."; \
	open "$(DEV_BUNDLE)"

install-local:
	@bash scripts/install-local.sh

# Daily local test loop: build → overwrite /Applications → Scripta Dev sign → verify → launch
# Prefer Terminal.app so Keychain can prompt. Example: make dev-test
# Args: make dev-test ARGS='--finish' / ARGS='--reset-permissions'
dev-test:
	@bash scripts/dev-test-install.sh $(ARGS)

install: setup-cert
	@set -e; \
	echo "Building release binary ..."; \
	$(SWIFT) build -c release; \
	BIN_PATH="$$($(SWIFT) build -c release --show-bin-path)"; \
	APP_BUNDLE="$(INSTALL_DIR)/$(APP).app"; \
	CONTENTS_DIR="$$APP_BUNDLE/Contents"; \
	MACOS_DIR="$$CONTENTS_DIR/MacOS"; \
	mkdir -p "$$MACOS_DIR"; \
	cp "$$BIN_PATH/$(APP)" "$$MACOS_DIR/$(APP)"; \
	cp "Sources/Scripta/Info.plist" "$$CONTENTS_DIR/Info.plist"; \
	xattr -cr "$$APP_BUNDLE"; \
	/usr/bin/codesign --force --sign "$(CERT_NAME)" \
		--entitlements $(ENTITLEMENTS) \
		--deep "$$APP_BUNDLE"; \
	echo ""; \
	echo "Installed to $(INSTALL_DIR)/$(APP).app"; \
	echo "Signed with certificate '$(CERT_NAME)'"; \
	echo ""; \
	echo "First launch: open /Applications/$(APP).app"; \
	echo "Grant Microphone + Screen Recording when prompted."

deploy: setup-cert
	@set -e; \
	echo "Building release binary for deployment ..."; \
	$(SWIFT) build -c release 2>&1; \
	BIN_PATH="$$($(SWIFT) build -c release --show-bin-path)"; \
	DEPLOY_DIR="build/deploy"; \
	APP_DIR="$$DEPLOY_DIR/$(APP).app/Contents"; \
	MACOS_DIR="$$APP_DIR/MacOS"; \
	rm -rf "$$DEPLOY_DIR"; \
	mkdir -p "$$MACOS_DIR"; \
	cp "$$BIN_PATH/$(APP)" "$$MACOS_DIR/$(APP)"; \
	cp "Sources/Scripta/Info.plist" "$$APP_DIR/Info.plist"; \
	xattr -cr "$$DEPLOY_DIR/$(APP).app"; \
	/usr/bin/codesign --force --sign "$(CERT_NAME)" \
		--entitlements Scripta-deploy.entitlements \
		--deep "$$DEPLOY_DIR/$(APP).app"; \
	echo ""; \
	echo "=== Deploy package ready ==="; \
	echo "App: $$DEPLOY_DIR/$(APP).app"; \
	echo "Signed with MINIMAL entitlements (audio-input only)."; \
	echo ""; \
	echo "To install on target Mac:"; \
	echo "  1. Copy $(APP).app to /Applications/"; \
	echo "  2. Run: xattr -cr /Applications/$(APP).app"; \
	echo "  3. Open from /Applications/ (not /tmp or ~/Downloads)"; \
	echo "  4. Grant permissions when prompted"; \
	echo ""; \
	cd "$$DEPLOY_DIR" && zip -r ../$(APP)-deploy.zip $(APP).app; \
	echo "Zip: build/$(APP)-deploy.zip ($$(du -h ../$(APP)-deploy.zip | cut -f1))"

test:
	$(SWIFT) test

clean:
	rm -rf .build build vendor Sources/CWhisper/lib/*.a

reset-permissions:
	tccutil reset ScreenCapture com.thehwang.scripta
	tccutil reset Microphone com.thehwang.scripta
	@echo ""
	@echo "TCC permissions reset. Re-launch the app to re-grant."
	@echo "If Screen Recording doesn't work, add the app manually:"
	@echo "  System Settings → Privacy & Security → Screen Recording → + → select Scripta"
