import SwiftUI

@main
struct PurePrompterApp: App {
    var body: some Scene {
        WindowGroup {
            MainCameraView()
                .onOpenURL { url in
                    ScriptImportBus.shared.handleIncomingFileURL(url)
                }
        }
    }
}
