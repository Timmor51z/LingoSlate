import Foundation

/// A request that can be pasted into any assistant, so a real summary needs no extra API key.
public enum SummaryPrompt {
    public static func make(for document: SessionDocument) -> String {
        let course = document.configuration.course
        let isMeeting = document.configuration.kind == .meeting
        var lines = [
            isMeeting
                ? "请用简体中文总结下面这场会议。"
                : "请用简体中文总结下面这节课，方便我课后复习。",
            "",
            "请按这个结构写：",
        ]
        lines += isMeeting
            ? ["1. 三到五句话概括讨论了什么", "2. 做出的决定", "3. 待办事项：谁、做什么、什么时候", "4. 还没解决的问题"]
            : ["1. 三到五句话概括这节课讲了什么", "2. 重要概念：每个用一两句话解释，附英文原词", "3. 作业、截止日期和考试信息", "4. 我标记过的地方分别在讲什么"]
        lines += [
            "",
            "要求：只根据下面的文字记录写，没有提到的不要补充。关键内容后面附上时间，例如 [12:30]。",
            "文字记录由语音识别生成，可能有听错的词；不确定的地方请标出来。",
            "",
        ]

        func append(_ label: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            lines.append("\(label)：\(value)")
        }
        append(isMeeting ? "会议" : "课程", course.name)
        append("主题", course.roughDescription)
        append(isMeeting ? "主持人" : "讲师", course.lecturerNames.joined(separator: "、"))

        let segments = document.segments
            .filter { !$0.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.startTime < $1.startTime }
        let markers = MarkerPlacement.markersBySegment(document.markers, segments: segments)
        let showsSpeakers = document.showsSpeakers
        lines += ["", "文字记录："]
        for segment in segments {
            var line = "[\(timestamp(segment.startTime))] "
            if showsSpeakers, let speaker = segment.speaker { line += "说话人 \(speaker)：" }
            line += segment.sourceText.split(whereSeparator: \.isNewline).joined(separator: " ")
            for marker in markers[segment.id] ?? [] { line += "【我标记的\(marker.kind.title)】" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private static func timestamp(_ time: TimeInterval) -> String {
        let seconds = max(0, Int(time))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

public extension MarkerKind {
    var title: String {
        switch self {
        case .bookmark: return "书签"
        case .important: return "重点"
        case .question: return "问题"
        case .actionItem: return "任务"
        }
    }
}

/// Finds the caption that was being spoken when the user added a marker.
public enum MarkerPlacement {
    public static func markersBySegment(
        _ markers: [SessionMarker],
        segments: [TranscriptSegment]
    ) -> [UUID: [SessionMarker]] {
        let segments = segments.sorted { $0.startTime < $1.startTime }
        guard let first = segments.first else { return [:] }
        return markers.sorted { $0.timestamp < $1.timestamp }.reduce(into: [:]) { result, marker in
            let segment = segments.last { $0.startTime <= marker.timestamp } ?? first
            result[segment.id, default: []].append(marker)
        }
    }
}

public extension SessionDocument {
    var showsSpeakers: Bool {
        configuration.kind == .meeting && segments.hasSeveralSpeakers
    }
}

public extension TranscriptSnapshot {
    var hasSeveralSpeakers: Bool { finalSegments.hasSeveralSpeakers }
}

private extension [TranscriptSegment] {
    /// A single speaker needs no label.
    var hasSeveralSpeakers: Bool {
        guard let first = lazy.compactMap(\.speaker).first else { return false }
        return contains { $0.speaker != nil && $0.speaker != first }
    }
}
