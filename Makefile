# ADB BLE — monorepo entry points.
#   make android   build debug APK      -> build/android/adb-ble.apk
#   make mac       build menubar .app   -> build/mac/AdbBle.app
#   make install   build + install mac  -> /Applications/AdbBle.app
#   make cert      create local "AdbBle Signing" cert in login keychain
#   make android-cert  create local Android release signing key
#   make clean     remove all build output

.PHONY: all android android-cert mac install cert clean

all: android mac

android:
	@./scripts/android-build.sh

mac:
	@./scripts/mac-build.sh

install: mac
	@./scripts/mac-install.sh

cert:
	@./scripts/mac-setup-cert.sh

android-cert:
	@./scripts/android-keystore.sh

clean:
	@rm -rf build android/build mac/.build
	@echo "clean: build artifacts removed"
