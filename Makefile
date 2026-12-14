APP_NAME   := MacAudioSync
BUILD_DIR  := build
APP        := $(BUILD_DIR)/$(APP_NAME).app
BIN        := .build/release/$(APP_NAME)

.PHONY: all app release debug test run zip icon clean xcodeproj appstore-archive appstore-upload

all: app

release:
	swift build -c release --product $(APP_NAME)

debug:
	swift build --product $(APP_NAME)

icon: Resources/AppIcon.icns

Resources/AppIcon.icns: scripts/make-icon.swift
	swift scripts/make-icon.swift Resources/AppIcon.icns

app: release icon
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp "$(BIN)" "$(APP)/Contents/MacOS/$(APP_NAME)"
	cp Resources/Info.plist "$(APP)/Contents/Info.plist"
	cp Resources/AppIcon.icns "$(APP)/Contents/Resources/AppIcon.icns"
	codesign --force --sign - --timestamp=none "$(APP)"
	@echo "Built $(APP)"

zip: app
	cd $(BUILD_DIR) && rm -f $(APP_NAME).zip && ditto -c -k --keepParent $(APP_NAME).app $(APP_NAME).zip
	@echo "Built $(BUILD_DIR)/$(APP_NAME).zip"

test:
	swift test

run: app
	open "$(APP)"

clean:
	rm -rf .build $(BUILD_DIR)

# --- Mac App Store (Speaker Sync): sandboxed, universal, signed through the Xcode account ---
AS_PROJECT := AppStore/SpeakerSync.xcodeproj
AS_ARCHIVE := $(BUILD_DIR)/SpeakerSync.xcarchive

xcodeproj:
	cd AppStore && xcodegen generate --spec project.yml

appstore-archive: xcodeproj
	rm -rf "$(AS_ARCHIVE)"
	xcodebuild -project $(AS_PROJECT) -scheme SpeakerSync -configuration Release \
		-destination 'generic/platform=macOS' -archivePath "$(AS_ARCHIVE)" \
		-allowProvisioningUpdates archive
	@echo "Archived $(AS_ARCHIVE)"

# Uploads the archive to App Store Connect (the app record must exist there first).
appstore-upload:
	xcodebuild -exportArchive -archivePath "$(AS_ARCHIVE)" \
		-exportOptionsPlist AppStore/ExportOptions.plist -exportPath "$(BUILD_DIR)/appstore-export" \
		-allowProvisioningUpdates
