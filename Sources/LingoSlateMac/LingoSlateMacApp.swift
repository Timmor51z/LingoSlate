import AppKit
import LingoSlateCore
import SwiftUI

@main
struct LingoSlateMacApp: App {
    static let mainWindowID = "classroom"

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // One microphone and one session, so there is only one window.
        Window("LingoSlate", id: Self.mainWindowID) {
            ClassroomWorkspaceView(model: appDelegate.model)
        }
        .defaultSize(width: 1_000, height: 680)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .windowArrangement) {
                Button("切换悬浮字幕") { appDelegate.model.showsFloatingCaptions.toggle() }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
            }
        }

        Settings {
            UserProfileSettingsView(
                profileStore: appDelegate.profileStore,
                sonioxCredentialStore: appDelegate.sonioxCredentialStore
            )
        }
    }
}

/// Owns the session, so closing the window or quitting cannot discard a running class.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let profileStore = UserProfileStore()
    let sonioxCredentialStore = SonioxCredentialStore()
    private(set) lazy var model = AppModel(
        profileStore: profileStore,
        sonioxCredentialStore: sonioxCredentialStore
    )
    private var floatingCaptions: FloatingCaptionController?
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        floatingCaptions = FloatingCaptionController(model: model)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(occlusionStateDidChange(_:)),
            name: NSApplication.didChangeOcclusionStateNotification,
            object: nil
        )
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            self,
            selector: #selector(workspaceWillSleep(_:)),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(workspaceDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// The strip counts as a visible window, so the Dock icon would otherwise do nothing.
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows: Bool
    ) -> Bool {
        guard model.showsFloatingCaptions else { return true }
        model.showsFloatingCaptions = false
        return false
    }

    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        guard model.isActive else { return .terminateNow }
        isTerminating = true
        Task {
            await model.finishForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc private func occlusionStateDidChange(_ notification: Notification) {
        model.setDisplayVisible(NSApplication.shared.occlusionState.contains(.visible))
    }

    @objc private func workspaceWillSleep(_ notification: Notification) {
        model.handleSystemWillSleep()
    }

    @objc private func workspaceDidWake(_ notification: Notification) {
        model.handleSystemDidWake()
    }
}
