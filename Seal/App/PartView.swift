import SwiftUI

/// Step 1 for YouTube: keep the full video, or pick chapters and ranges.
/// Each chapter or range is cut after the download and saved as its own video.
struct PartView: View {
    @Bindable var flow: LinkFlow

    var body: some View {
        if let info = flow.info {
            List {
                Section { VideoHeaderRow(info: info) }

                Section {
                    Button { flow.chooseFullVideo() } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Full video")
                                if let d = info.duration {
                                    Text("0:00–\(DownloadRecord.clock(d))")
                                        .font(.footnote.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.tint)
                                .opacity(flow.partMode == .full ? 1 : 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .tint(.primary)
                    .accessibilityAddTraits(flow.partMode == .full ? .isSelected : [])
                }

                if !info.chapters.isEmpty {
                    Section {
                        ChipLayout(spacing: 8) {
                            ForEach(info.chapters) { chapter in
                                ChapterChip(chapter: chapter, selected: flow.selectedChapters.contains(chapter.id)) {
                                    flow.toggleChapter(chapter)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    } header: {
                        Text("Chapters")
                    } footer: {
                        Text("Each chapter you pick is saved as its own video.")
                    }
                }

                ForEach($flow.customRanges) { $range in
                    Section {
                        RangeEditor(range: $range, total: info.duration ?? max(range.end, 60), chapters: info.chapters)
                    } header: {
                        HStack {
                            Text(flow.customRanges.count > 1 ? "Range \(index(of: range) + 1)" : "Range")
                            Spacer()
                            Button("Remove", role: .destructive) {
                                withAnimation { flow.removeRange(range) }
                            }
                            .font(.footnote)
                            .textCase(nil)
                        }
                    } footer: {
                        if !range.isValid(maxEnd: info.duration) {
                            Text("The end has to be at least 1 second after the start, and within the video.")
                                .foregroundStyle(.red)
                        }
                    }
                }

                Section {
                    Button {
                        withAnimation { flow.addRange() }
                    } label: {
                        Label(flow.customRanges.isEmpty ? "Choose a Range" : "Add Another Range", systemImage: "plus.circle")
                    }
                } footer: {
                    Text("Seal downloads the whole video, then cuts each part exactly and saves it as its own video.")
                }
            }
            .navigationTitle("Which Part?")
            .safeAreaBar(edge: .bottom) {
                Button {
                    flow.showQuality = true
                } label: {
                    Text(nextTitle).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(!flow.canContinueFromParts)
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
        }
    }

    private var nextTitle: String {
        let n = flow.plannedParts.count
        return flow.partMode == .full ? "Next" : n == 1 ? "Next · 1 Part" : "Next · \(n) Parts"
    }

    private func index(of range: ClipRange) -> Int {
        flow.customRanges.firstIndex { $0.id == range.id } ?? 0
    }
}

/// Thumbnail, title and channel for the top of each step.
struct VideoHeaderRow: View {
    let info: LinkInfo

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AsyncImage(url: info.thumbnailURL) { phase in
                ZStack {
                    Thumbnail(image: nil)
                    phase.image?.resizable().scaledToFill()
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .frame(width: 112, height: 63)
            .overlay(alignment: .bottomTrailing) {
                if let d = info.duration {
                    Text(DownloadRecord.clock(d))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(info.title).font(.headline).lineLimit(3)
                Text([info.uploader, info.siteName].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Chapters

private struct ChapterChip: View {
    let chapter: ClipRange
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(chapter.title ?? "Chapter")
                    .lineLimit(1)
                Text(DownloadRecord.clock(chapter.start))
                    .monospacedDigit()
                    .opacity(0.75)
            }
            .font(.subheadline)
        }
        .buttonBorderShape(.capsule)
        .modifier(ChipStyle(selected: selected))
        .accessibilityLabel("\(chapter.title ?? "Chapter"), \(chapter.label)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ChipStyle: ViewModifier {
    let selected: Bool
    func body(content: Content) -> some View {
        if selected {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered).tint(.primary)
        }
    }
}

/// Lays chips out in rows, wrapping to the next row when one is full.
struct ChipLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width.isFinite ? width : widest, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Range editing

struct RangeEditor: View {
    @Binding var range: ClipRange
    let total: Double
    let chapters: [ClipRange]

    var body: some View {
        VStack(spacing: 14) {
            RangeBar(range: $range, total: total, chapterStarts: chapters.map(\.start))
            HStack(spacing: 12) {
                TimeBox(label: "Start", seconds: $range.start, limit: 0...max(0, range.end - 1))
                TimeBox(label: "End", seconds: $range.end, limit: min(total, range.start + 1)...total)
            }
            Text("Length \(DownloadRecord.clock(max(0, range.length)))")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
    }
}

/// The video's timeline with the kept part highlighted. Drag either handle; each handle
/// is also adjustable with VoiceOver (swipe up or down moves it by 1 second).
private struct RangeBar: View {
    @Binding var range: ClipRange
    let total: Double
    let chapterStarts: [Double]
    @State private var dragStart: Double?
    @State private var dragEnd: Double?

    private let barHeight: CGFloat = 36
    private let handleWidth: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - handleWidth * 2)
            let x = { (t: Double) in handleWidth + CGFloat(t / max(total, 1)) * width }
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(.tertiarySystemFill))
                ForEach(chapterStarts.filter { $0 > 0 }, id: \.self) { s in
                    Rectangle()
                        .fill(.secondary.opacity(0.5))
                        .frame(width: 1.5, height: barHeight * 0.45)
                        .offset(x: x(s))
                }
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.accentColor.opacity(0.22))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 2.5)
                    }
                    .frame(width: max(handleWidth * 2, x(range.end) - x(range.start) + handleWidth * 2))
                    .offset(x: x(range.start) - handleWidth)
                handle(at: x(range.start) - handleWidth, label: "Start", value: range.start) { dx in
                    let base = dragStart ?? range.start
                    if dragStart == nil { dragStart = range.start }
                    range.start = min(max(0, (base + Double(dx / width) * total).rounded()), range.end - 1)
                } end: { dragStart = nil } adjust: { step in
                    range.start = min(max(0, range.start + step), range.end - 1)
                }
                handle(at: x(range.end), label: "End", value: range.end) { dx in
                    let base = dragEnd ?? range.end
                    if dragEnd == nil { dragEnd = range.end }
                    range.end = max(min(total, (base + Double(dx / width) * total).rounded()), range.start + 1)
                } end: { dragEnd = nil } adjust: { step in
                    range.end = max(min(total, range.end + step), range.start + 1)
                }
            }
        }
        .frame(height: barHeight)
        .sensoryFeedback(.selection, trigger: Int(range.start) + Int(range.end) * 100_000)
    }

    private func handle(at offset: CGFloat, label: String, value: Double,
                        drag: @escaping (CGFloat) -> Void, end: @escaping () -> Void,
                        adjust: @escaping (Double) -> Void) -> some View {
        Capsule()
            .fill(Color.accentColor)
            .frame(width: 5, height: barHeight * 0.55)
            .frame(width: handleWidth, height: barHeight)
            .frame(width: 44, height: 44)          // touch target
            .contentShape(Rectangle())
            .offset(x: offset - (44 - handleWidth) / 2)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag($0.translation.width) }
                    .onEnded { _ in end() }
            )
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(DownloadRecord.clock(value))
            .accessibilityAdjustableAction { direction in
                adjust(direction == .increment ? 1 : -1)
            }
    }
}

/// A time you can type ("1:30", "1:02:15" or seconds) or nudge by a second.
private struct TimeBox: View {
    let label: String
    @Binding var seconds: Double
    let limit: ClosedRange<Double>
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField("0:00", text: $text)
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .keyboardType(.numbersAndPunctuation)
                    .submitLabel(.done)
                    .focused($focused)
                    .onSubmit(commit)
                    .accessibilityLabel("\(label) time")
                Stepper("", value: Binding(get: { seconds }, set: { seconds = $0.clamped(to: limit) }),
                        in: limit, step: 1)
                    .labelsHidden()
                    .accessibilityLabel("\(label), one second")
            }
        }
        .padding(10)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onAppear { text = TimeText.format(seconds) }
        .onChange(of: seconds) { _, new in if !focused { text = TimeText.format(new) } }
        .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
    }

    private func commit() {
        if let value = TimeText.seconds(text) {
            seconds = value.clamped(to: limit)
        }
        text = TimeText.format(seconds)
    }
}

enum TimeText {
    static func format(_ seconds: Double) -> String { DownloadRecord.clock(seconds) }

    /// Reads "90", "1:30" or "1:02:15".
    static func seconds(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":").map(String.init)
        guard (1...3).contains(parts.count) else { return nil }
        let nums = parts.compactMap { Double($0) }
        guard nums.count == parts.count, nums.allSatisfy({ $0 >= 0 }) else { return nil }
        if nums.count > 1, nums.dropFirst().contains(where: { $0 >= 60 }) { return nil }
        return nums.reduce(0) { $0 * 60 + $1 }
    }
}

extension Comparable {
    func clamped(to r: ClosedRange<Self>) -> Self { min(max(self, r.lowerBound), r.upperBound) }
}
