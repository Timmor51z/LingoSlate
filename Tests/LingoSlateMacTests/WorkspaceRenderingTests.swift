import AppKit
import LingoSlateCore
import SwiftUI
import XCTest
@testable import LingoSlateMac

final class WorkspaceRenderingTests: XCTestCase {
    @MainActor
    func testFloatingCaptionsRenderTheNewestWords() throws {
        func segment(_ source: String, _ translation: String?) -> TranscriptSegment {
            TranscriptSegment(
                startTime: 0,
                endTime: 1,
                sourceText: source,
                translatedText: translation,
                state: .final,
                provider: "test"
            )
        }
        let snapshot = TranscriptSnapshot(
            finalSegments: [
                segment("Welcome back, everyone.", "欢迎大家回来。"),
                segment(
                    "Last week we compared the three cloud service models.",
                    "上周我们比较了三种云服务模型。"
                ),
            ],
            provisionalSegment: segment(
                "Today we look at who is responsible for security in each of them,",
                "今天我们来看看在每种模型中，由谁来负责安全，"
            )
        )
        let segments = FloatingCaptionContent.latestSegments(in: snapshot)
        XCTAssertEqual(segments.map(\.sourceText).last, snapshot.provisionalSegment?.sourceText)

        let renderer = ImageRenderer(
            content: FloatingCaptionContent(
                segments: segments,
                notice: nil,
                fontSize: 22,
                showsEnglish: true
            )
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(width: 760, height: 116)
            .background(Color.black.opacity(0.78))
        )
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage)
        XCTAssertEqual(image.size, CGSize(width: 760, height: 116))

        if let outputPath = ProcessInfo.processInfo.environment["LINGOSLATE_FLOATING_SNAPSHOT"] {
            let data = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            try XCTUnwrap(data.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: outputPath), options: .atomic)
        }
    }

    @MainActor
    func testFloatingCaptionsStartAtTheTopOfTheScreen() {
        let screen = NSRect(x: 0, y: 40, width: 1_440, height: 820)
        let frame = FloatingCaptionController.defaultFrame(in: screen)

        XCTAssertTrue(screen.contains(frame))
        XCTAssertEqual(frame.midX, screen.midX)
        XCTAssertLessThan(frame.height, screen.height / 6)
        XCTAssertGreaterThan(frame.minY, screen.midY)
    }

    @MainActor
    func testSummaryViewRendersAtMinimumWorkspaceWidth() throws {
        let summary = SessionSummary(
            overview: [
                "本节课介绍了移动计算系统如何在网络变化时保持任务连续性。",
                "重点比较了事件驱动架构、后台任务和状态恢复策略。",
            ],
            keyConcepts: [
                "Mobile Computing",
                "Event Loop",
                "State Restoration",
            ],
            actionItems: [
                "[42:15] 请在下周五之前提交架构设计作业，并在报告中说明离线同步策略。",
            ]
        )
        let renderer = ImageRenderer(
            content: SummaryContentView(summary: summary)
                .frame(width: 860, height: 480)
                .background(Color(nsColor: .windowBackgroundColor))
        )
        renderer.scale = 2

        let image = try XCTUnwrap(renderer.nsImage)
        let tiffData = try XCTUnwrap(image.tiffRepresentation)
        let representation = try XCTUnwrap(NSBitmapImageRep(data: tiffData))
        let pngData = try XCTUnwrap(
            representation.representation(using: .png, properties: [:])
        )

        XCTAssertEqual(image.size.width, 860, accuracy: 0.5)
        XCTAssertEqual(image.size.height, 480, accuracy: 0.5)
        XCTAssertGreaterThan(pngData.count, 10_000)

        let environment = ProcessInfo.processInfo.environment
        if let outputPath = environment["LINGOSLATE_SUMMARY_SNAPSHOT"]
            ?? environment["LECCUE_SUMMARY_SNAPSHOT"] {
            try pngData.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
        }
    }

    @MainActor
    func testWorkspaceRendersAtCompactWidth() throws {
        let suiteName = "LingoSlateWorkspaceLayoutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profileStore = UserProfileStore(
            defaults: defaults,
            storageKey: "test.profile",
            legacyStorageKeys: [],
            legacyBundleIdentifiers: [],
            defaultRegionCode: "NZ"
        )
        let renderer = ImageRenderer(
            content: ClassroomWorkspaceView(
                profileStore: profileStore,
                sonioxCredentialStore: SonioxCredentialStore()
            )
            .frame(width: 760, height: 520)
            .background(Color(nsColor: .windowBackgroundColor))
        )
        renderer.scale = 2

        let image = try XCTUnwrap(renderer.nsImage)
        let tiffData = try XCTUnwrap(image.tiffRepresentation)
        let representation = try XCTUnwrap(NSBitmapImageRep(data: tiffData))
        let pngData = try XCTUnwrap(
            representation.representation(using: .png, properties: [:])
        )

        XCTAssertEqual(image.size.width, 760, accuracy: 0.5)
        XCTAssertEqual(image.size.height, 520, accuracy: 0.5)
        XCTAssertGreaterThan(pngData.count, 10_000)

        if let outputPath = ProcessInfo.processInfo.environment["LINGOSLATE_WORKSPACE_SNAPSHOT"] {
            try pngData.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
        }
    }
}
