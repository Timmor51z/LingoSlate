import AVFoundation
import Combine
import LingoSlateAudio
import LingoSlateCore
import XCTest
@testable import LingoSlateMac

final class AppModelTests: XCTestCase {
    @MainActor
    func testTranscriptCorrectionsAreScopedByCourseLecturerAndAccent() throws {
        let suiteName = "LingoSlateCorrectionStore-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = TranscriptCorrectionStore(defaults: defaults)
        let course = Course(
            name: "Cloud Computing",
            lecturerNames: ["Dr Singh"],
            lecturerAccent: .indianEnglish
        )
        store.record(
            heard: "telephone as the service",
            corrected: "platform as a service",
            course: course
        )

        let terms = store.approvedTerms(for: course)
        XCTAssertEqual(terms.map(\.source), ["platform as a service"])
        XCTAssertEqual(terms.first?.aliases, ["telephone as the service"])
        XCTAssertTrue(
            store.approvedTerms(
                for: Course(
                    name: "Cloud Computing",
                    lecturerNames: ["Another lecturer"],
                    lecturerAccent: .indianEnglish
                )
            ).isEmpty
        )
    }

    @MainActor
    func testCourseNameIsOptionalForStartAndWarmup() throws {
        let suiteName = "LingoSlateAppModelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profileStore = UserProfileStore(
            defaults: defaults,
            legacyBundleIdentifiers: []
        )
        let model = AppModel(profileStore: profileStore)

        model.courseName = "   "

        XCTAssertTrue(model.canStart)
        XCTAssertTrue(model.canWarmUp)
        XCTAssertEqual(model.processingMode, .local)
    }

    @MainActor
    func testRecognitionFailureSalvagesRecordingAndSessionDocument() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateFailureSalvage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "LingoSlateFailureSalvageDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let capture = FailingTestAudioCapture()
        let recognition = FailingTestRecognitionEngine()
        let model = AppModel(
            profileStore: UserProfileStore(
                defaults: defaults,
                legacyBundleIdentifiers: []
            ),
            sessionDirectoryURL: directory,
            recognitionEngineFactory: { _ in recognition },
            audioCaptureFactory: { _ in capture }
        )

        model.startSession()
        try await waitUntil { model.lifecycleState == .running }
        let samples = (0..<16_000).map { index in
            Float(sin(2 * Double.pi * 440 * Double(index) / 16_000) * 0.2)
        }
        await capture.emit(
            AudioFrame(samples: samples, sampleRate: 16_000, capturedAt: 0)
        )
        try await waitUntil {
            if case .failed = model.lifecycleState { return true }
            return false
        }

        let documents = try await SessionStore(directoryURL: directory).list()
        let document = try XCTUnwrap(documents.first)
        let audioFileName = try XCTUnwrap(document.audioFileName)
        let audioURL = directory.appendingPathComponent(audioFileName)

        XCTAssertEqual(documents.count, 1)
        XCTAssertEqual(document.failureMessage, "Forced recognition failure")
        XCTAssertEqual(document.isPostProcessingComplete, false)
        XCTAssertEqual(document.audioCaptureDiagnostics?.inputDeviceUID, "test-mic")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertGreaterThan(try AVAudioFile(forReading: audioURL).length, 0)
    }

    @MainActor
    func testCancelDuringPreparationFinalizesRecognitionAndReturnsToIdle() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateCancelPreparation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "LingoSlateCancelPreparationDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recognition = PreparingTestRecognitionEngine()
        let model = AppModel(
            profileStore: UserProfileStore(
                defaults: defaults,
                legacyBundleIdentifiers: []
            ),
            sessionDirectoryURL: directory,
            recognitionEngineFactory: { _ in recognition },
            audioCaptureFactory: { _ in FailingTestAudioCapture() }
        )

        model.startSession()
        try await waitUntil { model.lifecycleState == .preparing }
        model.stopSession()
        try await waitUntil { model.lifecycleState == .idle }

        let finalizeCount = await recognition.finalizeCount
        XCTAssertEqual(finalizeCount, 1)
        XCTAssertTrue(model.canStart)
    }

    @MainActor
    func testSonioxModeUsesCloudRecognitionFactory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateSonioxMode-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "LingoSlateSonioxModeDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cloudRecognition = CompletingTestRecognitionEngine()
        let capture = FailingTestAudioCapture()
        var localFactoryCalls = 0
        var cloudFactoryCalls = 0
        let model = AppModel(
            profileStore: UserProfileStore(
                defaults: defaults,
                legacyBundleIdentifiers: []
            ),
            sonioxCredentialStore: SonioxCredentialStore(storedAPIKey: "test-key"),
            settingsDefaults: defaults,
            sessionDirectoryURL: directory,
            recognitionEngineFactory: { _ in
                localFactoryCalls += 1
                return CompletingTestRecognitionEngine()
            },
            sonioxRecognitionFactory: { _ in
                cloudFactoryCalls += 1
                return cloudRecognition
            },
            audioCaptureFactory: { _ in capture }
        )

        model.processingMode = .soniox
        model.startSession()
        try await waitUntil { model.lifecycleState == .running }
        let samples = (0..<16_000).map { index in
            Float(sin(2 * Double.pi * 440 * Double(index) / 16_000) * 0.2)
        }
        await capture.emit(
            AudioFrame(samples: samples, sampleRate: 16_000, capturedAt: 0)
        )

        XCTAssertEqual(localFactoryCalls, 0)
        XCTAssertEqual(cloudFactoryCalls, 1)
        let translationTargetLanguage = await cloudRecognition.translationTargetLanguage
        XCTAssertEqual(translationTargetLanguage, "zh")

        model.stopSession()
        try await waitUntil { model.lifecycleState == .completed }
        try await waitUntil { !model.statusMessage.hasPrefix("正在") }

        let documents = try await SessionStore(directoryURL: directory).list()
        let document = try XCTUnwrap(documents.first)
        let audioFileName = try XCTUnwrap(document.audioFileName)
        let audioURL = directory.appendingPathComponent(audioFileName)
        XCTAssertEqual(documents.count, 1)
        XCTAssertEqual(model.savedAudioURL, audioURL)
        XCTAssertFalse(model.statusMessage.contains("录音保存失败"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertGreaterThan(try AVAudioFile(forReading: audioURL).length, 0)
    }

    @MainActor
    func testRepeatedStopWhileFinalizingDoesNotRestartFinalization() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateRepeatedStop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "LingoSlateRepeatedStopDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recognition = DelayedCompletingTestRecognitionEngine()
        let model = AppModel(
            profileStore: UserProfileStore(
                defaults: defaults,
                legacyBundleIdentifiers: []
            ),
            sessionDirectoryURL: directory,
            recognitionEngineFactory: { _ in recognition },
            audioCaptureFactory: { _ in FailingTestAudioCapture() }
        )

        model.startSession()
        try await waitUntil { model.lifecycleState == .running }
        model.stopSession()
        try await waitUntil { model.lifecycleState == .finalizing }
        // The clock stops with the class, not when the last captions are done.
        let elapsed = try XCTUnwrap(model.elapsedTime(at: .distantFuture))
        XCTAssertLessThan(elapsed, 60)
        model.stopSession()
        try await waitUntil { model.lifecycleState == .completed }
        XCTAssertEqual(model.elapsedTime(at: .distantFuture), elapsed)

        let finalizeCount = await recognition.finalizeCount
        XCTAssertEqual(finalizeCount, 1)
    }

    @MainActor
    func testShortSystemSleepKeepsSessionRunning() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateShortSleep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "LingoSlateShortSleepDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            profileStore: UserProfileStore(
                defaults: defaults,
                legacyBundleIdentifiers: []
            ),
            settingsDefaults: defaults,
            sessionDirectoryURL: directory,
            recognitionEngineFactory: { _ in CompletingTestRecognitionEngine() },
            audioCaptureFactory: { _ in FailingTestAudioCapture() }
        )

        model.startSession()
        try await waitUntil { model.lifecycleState == .running }
        let sleepStartedAt = Date()
        model.handleSystemWillSleep(at: sleepStartedAt)
        model.handleSystemDidWake(
            at: sleepStartedAt.addingTimeInterval(10 * 60 - 1)
        )

        XCTAssertEqual(model.lifecycleState, .running)

        model.stopSession()
        try await waitUntil { model.lifecycleState == .completed }
    }

    @MainActor
    func testTenMinuteSystemSleepAutomaticallyEndsAtGraceDeadline() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateLongSleep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "LingoSlateLongSleepDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            profileStore: UserProfileStore(
                defaults: defaults,
                legacyBundleIdentifiers: []
            ),
            settingsDefaults: defaults,
            sessionDirectoryURL: directory,
            recognitionEngineFactory: { _ in CompletingTestRecognitionEngine() },
            audioCaptureFactory: { _ in FailingTestAudioCapture() }
        )

        model.startSession()
        try await waitUntil { model.lifecycleState == .running }
        let sleepStartedAt = Date()
        let expectedEnd = sleepStartedAt.addingTimeInterval(10 * 60)
        model.handleSystemWillSleep(at: sleepStartedAt)
        model.handleSystemDidWake(at: sleepStartedAt.addingTimeInterval(60 * 60))

        try await waitUntil { model.lifecycleState == .completed }
        let documents = try await SessionStore(directoryURL: directory).list()
        let document = try XCTUnwrap(documents.first)
        let actualEnd = try XCTUnwrap(document.endedAt)

        XCTAssertEqual(actualEnd.timeIntervalSince1970,
                       expectedEnd.timeIntervalSince1970,
                       accuracy: 0.01)
        XCTAssertTrue(model.statusMessage.contains("休眠超过 10 分钟"))
    }

    @MainActor
    func testWakeCaptureFailureStillUsesSleepAutoStopDeadline() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateSleepFailureRace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "LingoSlateSleepFailureRaceDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let capture = FailingTestAudioCapture()
        let model = AppModel(
            profileStore: UserProfileStore(
                defaults: defaults,
                legacyBundleIdentifiers: []
            ),
            settingsDefaults: defaults,
            sessionDirectoryURL: directory,
            recognitionEngineFactory: { _ in FailingTestRecognitionEngine() },
            audioCaptureFactory: { _ in capture }
        )

        model.startSession()
        try await waitUntil { model.lifecycleState == .running }
        let sessionStartedAt = try XCTUnwrap(model.startedAt)
        let sleepStartedAt = Date().addingTimeInterval(-(10 * 60 + 1))
        let expectedEnd = max(
            sleepStartedAt.addingTimeInterval(10 * 60),
            sessionStartedAt
        )
        model.handleSystemWillSleep(at: sleepStartedAt)
        await capture.emit(
            AudioFrame(samples: Array(repeating: 0.1, count: 16_000),
                       sampleRate: 16_000,
                       capturedAt: 0)
        )

        try await waitUntil {
            if case .failed = model.lifecycleState { return true }
            return false
        }
        let documents = try await SessionStore(directoryURL: directory).list()
        let document = try XCTUnwrap(documents.first)
        let actualEnd = try XCTUnwrap(document.endedAt)

        XCTAssertEqual(actualEnd.timeIntervalSince1970,
                       expectedEnd.timeIntervalSince1970,
                       accuracy: 0.01)
        XCTAssertTrue(model.statusMessage.contains("休眠超过 10 分钟"))
    }

    @MainActor
    func testSonioxFailureKeepsRecordingUntilTheUserStops() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateSonioxFailure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "LingoSlateSonioxFailureDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let capture = FailingTestAudioCapture()
        let recognition = FailingTestRecognitionEngine()
        let model = AppModel(
            profileStore: UserProfileStore(defaults: defaults, legacyBundleIdentifiers: []),
            sonioxCredentialStore: SonioxCredentialStore(storedAPIKey: "test-key"),
            settingsDefaults: defaults,
            sessionDirectoryURL: directory,
            sonioxRecognitionFactory: { _ in recognition },
            audioCaptureFactory: { _ in capture }
        )
        let frame = AudioFrame(
            samples: Array(repeating: 0.1, count: 16_000),
            sampleRate: 16_000,
            capturedAt: 0
        )

        model.processingMode = .soniox
        model.startSession()
        try await waitUntil { model.lifecycleState == .running }
        await capture.emit(frame)
        try await waitUntil { model.hasCaptionProblem }
        XCTAssertEqual(model.lifecycleState, .running)
        await capture.emit(frame)

        await model.finishForTermination()

        XCTAssertEqual(model.lifecycleState, .completed)
        let documents = try await SessionStore(directoryURL: directory).list()
        let document = try XCTUnwrap(documents.first)
        XCTAssertEqual(document.failureMessage, "字幕中途停止：Forced recognition failure")
        let audioURL = directory.appendingPathComponent(
            try XCTUnwrap(document.audioFileName)
        )
        XCTAssertGreaterThan(try AVAudioFile(forReading: audioURL).length, 16_000)
    }

    @MainActor
    func testRetranscriptionReplacesCaptionsOnlyWhenEnabled() async throws {
        for isEnabled in [true, false] {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("LingoSlateRetranscribe-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let suiteName = "LingoSlateRetranscribeDefaults-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(isEnabled, forKey: AppModel.retranscribesWithSonioxKey)
            let capture = FailingTestAudioCapture()
            let model = AppModel(
                profileStore: UserProfileStore(defaults: defaults, legacyBundleIdentifiers: []),
                sonioxCredentialStore: SonioxCredentialStore(storedAPIKey: "test-key"),
                settingsDefaults: defaults,
                sessionDirectoryURL: directory,
                sonioxRecognitionFactory: { _ in CompletingTestRecognitionEngine() },
                recordingTranscriberFactory: { _ in StubRecordingTranscriber() },
                audioCaptureFactory: { _ in capture }
            )

            model.processingMode = .soniox
            model.startSession()
            try await waitUntil { model.lifecycleState == .running }
            await capture.emit(
                AudioFrame(
                    samples: Array(repeating: 0.1, count: 16_000),
                    sampleRate: 16_000,
                    capturedAt: 0
                )
            )
            model.stopSession()
            try await waitUntil { model.lifecycleState == .completed }

            let documents = try await SessionStore(directoryURL: directory).list()
            let document = try XCTUnwrap(documents.first)
            XCTAssertEqual(
                document.segments.map(\.sourceText),
                isEnabled ? ["From the recording."] : []
            )
        }
    }

    @MainActor
    func testMeetingSourcesUseSystemAudio() async throws {
        for (source, includesMicrophone) in [(AudioSource.systemAudio, false), (.mixed, true)] {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("LingoSlateSystemAudio-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let suiteName = "LingoSlateSystemAudioDefaults-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            var requested: [Bool] = []
            let model = AppModel(
                profileStore: UserProfileStore(defaults: defaults, legacyBundleIdentifiers: []),
                settingsDefaults: defaults,
                sessionDirectoryURL: directory,
                recognitionEngineFactory: { _ in CompletingTestRecognitionEngine() },
                audioCaptureFactory: { _ in
                    XCTFail("Expected system audio")
                    return FailingTestAudioCapture()
                },
                systemAudioCaptureFactory: { includesMicrophone, _ in
                    requested.append(includesMicrophone)
                    return FailingTestAudioCapture()
                }
            )

            var statuses: [String] = []
            let observation = model.$statusMessage.sink { statuses.append($0) }
            defer { observation.cancel() }

            model.audioSource = source
            XCTAssertTrue(model.canStart)
            model.startSession()
            try await waitUntil { model.lifecycleState == .running }
            XCTAssertEqual(requested, [includesMicrophone])
            XCTAssertTrue(statuses.contains { $0.contains("正在连接电脑声音") })
            XCTAssertFalse(statuses.contains { $0.contains("正在连接麦克风") })
            model.stopSession()
            try await waitUntil { model.lifecycleState == .completed }
        }
    }

    @MainActor
    func testRetranscribingASavedSessionReplacesItsCaptions() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateOldSession-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "LingoSlateOldSessionDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let session = SessionDocument(
            configuration: SessionConfiguration(course: Course(name: "Cloud")),
            audioFileName: "recording.m4a",
            failureMessage: "字幕中途停止"
        )
        let store = SessionStore(directoryURL: directory)
        try await store.save(session)
        let model = AppModel(
            profileStore: UserProfileStore(defaults: defaults, legacyBundleIdentifiers: []),
            settingsDefaults: defaults,
            sessionDirectoryURL: directory,
            recordingTranscriberFactory: { _ in StubRecordingTranscriber() }
        )

        do {
            _ = try await model.retranscribe(session)
            XCTFail("Expected a missing recording to be reported")
        } catch {
            XCTAssertEqual(error.localizedDescription, "没有找到这节课堂的录音")
        }

        try Data("audio".utf8).write(to: directory.appendingPathComponent("recording.m4a"))
        let updated = try await model.retranscribe(session)
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved.segments.map(\.sourceText), ["From the recording."])
        XCTAssertEqual(saved.segments.map(\.translatedText), ["来自录音。"])
        XCTAssertNil(saved.failureMessage)
        XCTAssertEqual(updated.segments, saved.segments)
    }

    @MainActor
    func testPlaybackFollowsTheCaptions() {
        let segments = [0.0, 10, 20].map { start in
            TranscriptSegment(
                startTime: start,
                endTime: start + 5,
                sourceText: "Caption",
                state: .final,
                provider: "test"
            )
        }

        XCTAssertEqual(SessionAudioPlayer.segmentID(at: 12, in: segments), segments[1].id)
        XCTAssertEqual(SessionAudioPlayer.segmentID(at: 18, in: segments), segments[1].id)
        XCTAssertEqual(SessionAudioPlayer.segmentID(at: 20, in: segments), segments[2].id)
        XCTAssertNil(SessionAudioPlayer.segmentID(at: 1, in: []))
    }

    @MainActor
    func testSessionIsSavedBeforeTheFirstCaption() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateFirstSave-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "LingoSlateFirstSaveDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(
            profileStore: UserProfileStore(defaults: defaults, legacyBundleIdentifiers: []),
            settingsDefaults: defaults,
            sessionDirectoryURL: directory,
            recognitionEngineFactory: { _ in CompletingTestRecognitionEngine() },
            audioCaptureFactory: { _ in FailingTestAudioCapture() }
        )

        model.startSession()
        try await waitUntil { model.lifecycleState == .running }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        var saved: [SessionDocument] = []
        while saved.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            saved = try await SessionStore(directoryURL: directory).list()
        }

        XCTAssertEqual(saved.count, 1)
        XCTAssertNil(saved.first?.endedAt)
        model.stopSession()
        try await waitUntil { model.lifecycleState == .completed }
    }

    @MainActor
    func testRecoveredRecordingWithoutASessionAppearsInHistory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateOrphan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "LingoSlateOrphanDefaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let sessionID = UUID()
        try Data(count: 64_000).write(
            to: directory.appendingPathComponent(
                ".\(sessionID.uuidString)-\(UUID().uuidString)-16000.pcm"
            )
        )

        let model = AppModel(
            profileStore: UserProfileStore(defaults: defaults, legacyBundleIdentifiers: []),
            settingsDefaults: defaults,
            sessionDirectoryURL: directory
        )
        try await waitUntil { model.statusMessage.contains("已恢复") }

        let recovered = try await SessionStore(directoryURL: directory).load(id: sessionID)
        XCTAssertEqual(recovered.audioFileName, "\(sessionID.uuidString).m4a")
        XCTAssertNotNil(recovered.failureMessage)
        XCTAssertNotNil(recovered.endedAt)
    }

    @MainActor
    func testProcessingModeIsRemembered() throws {
        let suiteName = "LingoSlateProcessingMode-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let makeModel = {
            AppModel(
                profileStore: UserProfileStore(defaults: defaults, legacyBundleIdentifiers: []),
                settingsDefaults: defaults
            )
        }

        makeModel().processingMode = .soniox

        XCTAssertEqual(makeModel().processingMode, .soniox)
    }

    @MainActor
    func testRememberedHighAccuracyIsReplacedWhereItCannotRun() throws {
        let suiteName = "LingoSlateHighAccuracy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credentials = SonioxCredentialStore(storedAPIKey: "")
        let makeModel = { (reason: String?) in
            AppModel(
                profileStore: UserProfileStore(defaults: defaults, legacyBundleIdentifiers: []),
                sonioxCredentialStore: credentials,
                settingsDefaults: defaults,
                highAccuracyUnavailableReason: reason
            )
        }
        makeModel(nil).processingMode = .highAccuracy

        XCTAssertEqual(makeModel(nil).processingMode, .highAccuracy)

        // Without a key the replacement must stay on this Mac.
        let expected: ProcessingMode = credentials.hasAPIKey ? .soniox : .local
        let model = makeModel("不支持高精度")
        XCTAssertEqual(model.processingMode, expected)
        XCTAssertTrue(model.statusMessage.hasPrefix("不支持高精度"))

        let nextLaunch = makeModel("不支持高精度")
        XCTAssertEqual(nextLaunch.processingMode, expected)
        XCTAssertEqual(nextLaunch.statusMessage, "就绪")
    }

    @MainActor
    func testLaunchDoesNotWaitForTheKeychain() async throws {
        for storedMode in [ProcessingMode.soniox, .highAccuracy] {
            let suiteName = "LingoSlateKeychain-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let profileStore = UserProfileStore(defaults: defaults, legacyBundleIdentifiers: [])
            AppModel(
                profileStore: profileStore,
                sonioxCredentialStore: SonioxCredentialStore(storedAPIKey: ""),
                settingsDefaults: defaults,
                highAccuracyUnavailableReason: nil
            ).processingMode = storedMode
            // Stands in for the system prompt, which blocks until the user answers.
            let prompt = DispatchSemaphore(value: 0)
            let credentials = SonioxCredentialStore(read: {
                prompt.wait()
                return "test-key"
            })

            let model = AppModel(
                profileStore: profileStore,
                sonioxCredentialStore: credentials,
                settingsDefaults: defaults,
                highAccuracyUnavailableReason: "不支持高精度"
            )

            XCTAssertTrue(model.isLoadingAPIKey)
            // Soniox needs the key. On-device recognition does not.
            XCTAssertEqual(model.canStart, storedMode != .soniox)

            prompt.signal()
            try await waitUntil { !model.isLoadingAPIKey }
            XCTAssertEqual(credentials.storedAPIKey, "test-key")
            XCTAssertEqual(model.processingMode, .soniox)
            XCTAssertTrue(model.canStart)
        }
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition())
    }
}

private enum ForcedRecognitionError: LocalizedError {
    case failed

    var errorDescription: String? { "Forced recognition failure" }
}

private actor FailingTestRecognitionEngine: SpeechRecognitionEngine {
    nonisolated let events: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private var isFinished = false

    init() {
        let pair = AsyncStream<RecognitionEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func start(configuration: RecognitionConfiguration) async throws {
        continuation.yield(.started)
    }

    func accept(_ frame: AudioFrame) async throws {
        throw ForcedRecognitionError.failed
    }

    func finalize() async throws {
        guard !isFinished else { return }
        isFinished = true
        continuation.finish()
    }
}

private struct StubRecordingTranscriber: RecordingTranscriptionEngine {
    func transcribe(
        fileURL: URL,
        configuration: RecognitionConfiguration
    ) async throws -> [BilingualRecognitionResult] {
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        return [
            BilingualRecognitionResult(
                id: UUID(),
                sourceText: "From the recording.",
                translatedText: "来自录音。",
                sourceLanguage: "en",
                startTime: 0,
                endTime: 1,
                recognitionProvider: "test",
                translationProvider: "test"
            ),
        ]
    }
}

private actor PreparingTestRecognitionEngine: SpeechRecognitionEngine {
    nonisolated let events: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private(set) var finalizeCount = 0

    init() {
        let pair = AsyncStream<RecognitionEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func start(configuration: RecognitionConfiguration) async throws {
        continuation.yield(.started)
        try await Task.sleep(for: .seconds(30))
    }

    func accept(_ frame: AudioFrame) async throws {}

    func finalize() async throws {
        finalizeCount += 1
        continuation.finish()
    }
}

private actor CompletingTestRecognitionEngine: SpeechRecognitionEngine {
    nonisolated let events: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private(set) var translationTargetLanguage: String?

    init() {
        let pair = AsyncStream<RecognitionEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func start(configuration: RecognitionConfiguration) async throws {
        translationTargetLanguage = configuration.translationTargetLanguage
        continuation.yield(.started)
    }

    func accept(_ frame: AudioFrame) async throws {}

    func finalize() async throws {
        continuation.yield(.finished)
        continuation.finish()
    }
}

private actor DelayedCompletingTestRecognitionEngine: SpeechRecognitionEngine {
    nonisolated let events: AsyncStream<RecognitionEvent>
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private(set) var finalizeCount = 0

    init() {
        let pair = AsyncStream<RecognitionEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }

    func start(configuration: RecognitionConfiguration) async throws {
        continuation.yield(.started)
    }

    func accept(_ frame: AudioFrame) async throws {}

    func finalize() async throws {
        finalizeCount += 1
        try await Task.sleep(for: .milliseconds(150))
        continuation.yield(.finished)
        continuation.finish()
    }
}

private actor FailingTestAudioCapture: RecordingAudioCaptureEngine {
    nonisolated let events: AsyncStream<AudioCaptureEvent>
    nonisolated let recordingFrames: AsyncStream<AudioFrame>
    private let eventContinuation: AsyncStream<AudioCaptureEvent>.Continuation
    private let recordingContinuation: AsyncStream<AudioFrame>.Continuation
    private var isStopped = false

    init() {
        let eventPair = AsyncStream<AudioCaptureEvent>.makeStream()
        let recordingPair = AsyncStream<AudioFrame>.makeStream()
        events = eventPair.stream
        recordingFrames = recordingPair.stream
        eventContinuation = eventPair.continuation
        recordingContinuation = recordingPair.continuation
    }

    func requestPermission() async -> Bool { true }

    func start() async throws {
        eventContinuation.yield(.started(sampleRate: 16_000))
    }

    func emit(_ frame: AudioFrame) {
        recordingContinuation.yield(frame)
        eventContinuation.yield(.frame(frame))
    }

    func stop() async {
        guard !isStopped else { return }
        isStopped = true
        eventContinuation.yield(.stopped)
        eventContinuation.finish()
        recordingContinuation.finish()
    }

    func captureDiagnostics() async -> AudioCaptureDiagnostics? {
        AudioCaptureDiagnostics(
            inputDeviceName: "Test Microphone",
            inputDeviceUID: "test-mic",
            inputSampleRate: 16_000
        )
    }
}
