import AppKit
import Combine
import LingoSlateCore
import SwiftUI

/// Shows the current captions in a small strip above other apps, such as a video meeting.
@MainActor
final class FloatingCaptionController: NSObject {
    private static let frameName = "FloatingCaptions"

    private let model: AppModel
    private var panel: NSPanel?
    private weak var mainWindow: NSWindow?
    private var cancellable: AnyCancellable?

    init(model: AppModel) {
        self.model = model
        super.init()
        cancellable = model.$showsFloatingCaptions
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] isShown in
                if isShown { self?.show() } else { self?.hide() }
            }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidDeminiaturize(_:)),
            name: NSWindow.didDeminiaturizeNotification,
            object: nil
        )
    }

    /// Below the menu bar the strip covers a browser's toolbar rather than the meeting, whose
    /// controls are at the bottom.
    static func defaultFrame(in visibleFrame: NSRect) -> NSRect {
        let size = NSSize(width: min(760, visibleFrame.width * 0.6), height: 116)
        return NSRect(
            x: visibleFrame.midX - size.width / 2,
            y: visibleFrame.maxY - size.height - 4,
            width: size.width,
            height: size.height
        )
    }

    private func show() {
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.contentView = FloatingCaptionHostingView(
            rootView: FloatingCaptionView(model: model, transcript: model.transcript)
        )
        panel.orderFrontRegardless()

        mainWindow = NSApp.windows.first {
            $0.identifier?.rawValue.contains(LingoSlateMacApp.mainWindowID) == true
        } ?? NSApp.mainWindow
        mainWindow?.miniaturize(nil)
    }

    private func hide() {
        panel?.orderOut(nil)
        // Without its view the hidden strip does not redraw.
        panel?.contentView = nil
        guard let mainWindow else { return }
        if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.title = "悬浮字幕"
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .statusBar
        // Also show it on the space of a meeting in full screen.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 320, height: 72)

        let isRestored = panel.setFrameUsingName(Self.frameName)
        let isOnScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(panel.frame) }
        if !isRestored || !isOnScreen, let screen = NSScreen.main {
            panel.setFrame(Self.defaultFrame(in: screen.visibleFrame), display: false)
        }
        panel.setFrameAutosaveName(Self.frameName)
        return panel
    }

    /// Opening the main window from the Dock also ends the strip.
    @objc private func windowDidDeminiaturize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === mainWindow else { return }
        model.showsFloatingCaptions = false
    }
}

/// The strip never becomes the active window, so its buttons must react to the first click.
private final class FloatingCaptionHostingView: NSHostingView<FloatingCaptionView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct FloatingCaptionView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var transcript: LiveTranscript
    @AppStorage("lingoslate.floating-font-size.v1") private var fontSize = 22.0
    @AppStorage("lingoslate.floating-shows-english.v1") private var showsEnglish = true

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            FloatingCaptionContent(
                segments: FloatingCaptionContent.latestSegments(in: transcript.snapshot),
                notice: notice,
                fontSize: fontSize,
                showsEnglish: showsEnglish,
                showsSpeakers: model.sessionKind == .meeting
                    && transcript.snapshot.hasSeveralSpeakers
            )
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .allowsWindowActivationEvents(true)

            controls
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 10))
        .environment(\.colorScheme, .dark)
    }

    /// Problems are always shown; routine status only while there is nothing to read.
    private var notice: String? {
        if model.lifecycleState != .running || model.hasCaptionProblem {
            return model.statusMessage
        }
        if model.isSystemAudioMissing { return "还没听到电脑声音，请检查系统录音权限" }
        let snapshot = transcript.snapshot
        return snapshot.finalSegments.isEmpty && snapshot.provisionalSegment == nil
            ? "正在收听，等待字幕"
            : nil
    }

    private var controls: some View {
        VStack(spacing: 6) {
            Button(action: { model.showsFloatingCaptions = false }) {
                Image(systemName: "pip.exit")
            }
            .help("返回主窗口")

            Menu {
                Button("放大字幕") { fontSize = min(36, fontSize + 2) }
                Button("缩小字幕") { fontSize = max(14, fontSize - 2) }
                Toggle("显示英文", isOn: $showsEnglish)
            } label: {
                Image(systemName: "textformat.size")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help("字幕大小和语言")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.white.opacity(0.7))
        .frame(width: 22)
    }
}

struct FloatingCaptionContent: View {
    let segments: [TranscriptSegment]
    let notice: String?
    let fontSize: Double
    let showsEnglish: Bool
    var showsSpeakers = false

    /// Enough to finish reading the previous sentence while the next one appears.
    static func latestSegments(in snapshot: TranscriptSnapshot) -> [TranscriptSegment] {
        var segments = Array(snapshot.finalSegments.suffix(3))
        if let provisional = snapshot.provisionalSegment { segments.append(provisional) }
        return Array(segments.suffix(3))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(segments) { segment in
                caption(segment, isCurrent: segment.id == segments.last?.id)
            }
            if let notice {
                Text(notice)
                    .font(.system(size: 13))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // The newest words stay visible; older ones leave at the top.
        .frame(
            maxWidth: .infinity,
            minHeight: 0,
            maxHeight: .infinity,
            alignment: .bottomLeading
        )
        .clipped()
    }

    private func caption(_ segment: TranscriptSegment, isCurrent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if showsSpeakers, let speaker = segment.speaker { SpeakerLabel(speaker: speaker) }
            if let translatedText = segment.translatedText {
                Text(translatedText)
                    .font(.system(size: fontSize, weight: .semibold))
            }
            if showsEnglish || segment.translatedText == nil {
                Text(segment.sourceText)
                    .font(.system(size: max(12, fontSize * 0.64)))
                    .opacity(0.8)
            }
        }
        .foregroundStyle(.white.opacity(isCurrent ? 1 : 0.55))
        .fixedSize(horizontal: false, vertical: true)
    }
}
