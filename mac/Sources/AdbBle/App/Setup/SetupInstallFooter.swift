import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SetupInstallFooter: View {
    let setup: SetupCoordinator

    var body: some View {
        SetupFooter {
            SetupSecondaryButton(title: "Choose APK…", systemImage: "folder", isEnabled: !setup.activity.isWorking) {
                chooseAPK()
            }
            if setup.isInstalled && setup.intent == .addPhone && !setup.needsReplace {
                SetupSecondaryButton(
                    title: "Use Installed App",
                    isEnabled: !setup.activity.isWorking && !setup.isCheckingInstall
                ) {
                    setup.continueWithInstalledApp()
                }
            }
            Spacer(minLength: 0)
            if setup.needsReplace {
                SetupPrimaryButton(
                    title: "Replace App",
                    isLoading: setup.activity.isWorking,
                    isEnabled: setup.attachedDevice != nil
                ) {
                    Task { await setup.replaceInstalledApp() }
                }
            } else {
                SetupPrimaryButton(
                    title: setup.intent.installAction,
                    isLoading: setup.activity.isWorking,
                    isEnabled: setup.attachedDevice != nil && setup.hasStoredAPK && !setup.activity.isWorking
                ) {
                    Task { await setup.install() }
                }
            }
        }
    }

    func chooseAPK() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Use APK"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setup.chooseAPK(url)
    }
}
