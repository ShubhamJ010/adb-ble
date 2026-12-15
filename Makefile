# ADB BLE entry points. The Mac app is the product; it carries the signed
# release APK inside its bundle.
#   make           build menubar .app   -> build/mac/AdbBle.app
#   make install   build + install mac  -> /Applications/AdbBle.app
#   make android   rebuild the release APK the Mac app bundles
#   make cert      create local "AdbBle Signing" cert in login keychain
#   make android-cert  create local Android release signing key
#   make clean     remove all build output

.PHONY: all android android-release android-cert mac fast install cert clean

all: mac

android:
	@./scripts/android-build.sh

android-release:
	@CONFIG=release ./scripts/android-build.sh

mac: android-release
	@./scripts/mac-build.sh

# Dev loop only: debug build into existing bundle, no Android/APK/appex.
# Run `make mac` once first.
fast:
	@./scripts/mac-fast.sh

install: mac
	@./scripts/mac-install.sh

cert:
	@./scripts/mac-setup-cert.sh

android-cert:
	@./scripts/android-keystore.sh

clean:
	@rm -rf build android/build mac/.build
	@echo "clean: build artifacts removed"
