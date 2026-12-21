import SwiftUI

/// Everything ClipBubble keeps, as a grid by day, with search and filters by type and by device.
struct LibraryView: View {
    @EnvironmentObject var model: Model
    @Binding var query: String
    let header: Color
    let quiet: Color
    @State private var look: Look?
    /// The device an item came from; "" is this iPhone, nil is everywhere.
    @State private var from: String?
    @State private var all: [Clip] = []
    @State private var loaded = false
    /// Worked out when the items or the filters change, not on every redraw: the model publishes often (every toast
    /// and link change) and grouping thousands of items each time made the grid hitch.
    @State private var days: [Day] = []
    @State private var counts: [Look: Int] = [:]
    @State private var origins: Set<String> = []
    @Namespace private var chips
    @State private var viewing: Clip?
    @Environment(\.dynamicTypeSize) private var size

    struct Day: Identifiable {
        let day: Date
        let clips: [Clip]
        var id: Date { day }
    }

    private var isEmpty: Bool { days.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            filters
            collection
        }
    }

    private var collection: some View {
        ScrollView {
            if loaded && isEmpty {
                ContentUnavailableView(!query.isEmpty ? "No matches" : all.isEmpty ? "Nothing copied yet" : "Nothing here",
                                       systemImage: look?.symbol ?? "square.grid.2x2",
                                       description: Text(!query.isEmpty ? "Try other words or another filter."
                                                         : all.isEmpty ? "Copy something on a linked computer, or tap Add." : "Try another filter."))
                    .padding(.top, 60)
                    .transition(.opacity)
            }
            grid
        }
        .background(Brand.background)
        .scrollDismissesKeyboard(.interactively)
        // One task for both: typing and a burst of arrivals each settle before the history is read again.
        .task(id: "\(model.revision)|\(query)") {
            if loaded {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
            }
            await fetch()
        }
        .refreshable {
            model.redialAll()
            await fetch()
        }
        .onChange(of: look) { withAnimation(.easeOut(duration: 0.16)) { regroup() } }
        .onChange(of: from) { withAnimation(.easeOut(duration: 0.16)) { regroup() } }
        .navigationDestination(item: $viewing) { ClipDetail(clip: $0) }
        .toast(model.line)
    }

    /// Reads the history off the main thread, then shows it.
    private func fetch() async {
        let q = query
        let (clips, kinds, from) = await Task.detached(priority: .userInitiated) {
            let clips = DB().clips(limit: 5000, query: q.isEmpty ? nil : q, preview: true)
            return (clips, Dictionary(grouping: clips, by: \.look).mapValues(\.count), Set(clips.map(\.origin)))
        }.value
        guard !Task.isCancelled, q == query else { return }
        withAnimation(loaded ? .easeOut(duration: 0.16) : nil) {
            all = clips
            counts = kinds
            origins = from
            regroup()
            loaded = true
        }
    }

    private func regroup() {
        let shown = all.filter { (look == nil || $0.look == look) && (from == nil || $0.origin == from) }
        let calendar = Calendar.current
        days = Dictionary(grouping: shown) { calendar.startOfDay(for: $0.created) }
            .sorted { $0.key > $1.key }.map { Day(day: $0.key, clips: $0.value) }
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: size >= .xxLarge ? 266 : 138), spacing: 10)], spacing: 10, pinnedViews: [.sectionHeaders]) {
            ForEach(days) { d in
                Section {
                    ForEach(d.clips, id: \.hash) { c in
                        Button { model.copy(c) } label: {
                            LibraryTile(clip: c, device: c.origin.isEmpty ? nil : model.devices[c.origin])
                        }
                        .buttonStyle(Pressable())
                        .clipMenu(c) { viewing = c }
                    }
                } header: {
                    Text(title(d.day)).font(.label(19, relativeTo: .headline)).tracking(-0.55).foregroundStyle(Brand.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 12).padding(.bottom, 1)
                        .accessibilityAddTraits(.isHeader)
                        .background(Brand.background)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 22)
        .animation(.easeOut(duration: 0.16), value: look)
        .animation(.easeOut(duration: 0.16), value: from)
    }

    /// Devices with something in the library. Names arrive for every device a computer knows, used or not.
    private var sources: [(key: String, value: String)] {
        model.devices.filter { origins.contains($0.key) }.sorted { $0.value < $1.value }
    }

    @State private var filterWidth: CGFloat = 0
    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 1) {
                chip("All", count: all.count, on: look == nil) { withAnimation(.easeOut(duration: 0.16)) { look = nil } }
                ForEach(Look.allCases) { l in
                    chip(l.rawValue, count: counts[l] ?? 0, on: look == l) { withAnimation(.easeOut(duration: 0.16)) { look = look == l ? nil : l } }
                }
                if !sources.isEmpty || from != nil {
                    Menu {
                        Picker("From", selection: $from) {
                            Text("Everywhere").tag(String?.none)
                            Text("This iPhone").tag(String?.some(""))
                            ForEach(sources, id: \.key) { Text($0.value).tag(String?.some($0.key)) }
                        }
                    } label: {
                        Label(from.map { $0.isEmpty ? "This iPhone" : model.devices[$0] ?? "Device" } ?? "From", systemImage: "laptopcomputer.and.iphone")
                            .font(.label(14, relativeTo: .subheadline))
                            .frame(minHeight: 44)
                            .padding(.horizontal, 10)
                            .foregroundStyle(from == nil ? quiet : K.coral)
                    }
                }
            }
            .padding(.horizontal, 14)
            .frame(minWidth: filterWidth)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { filterWidth = $0 }
        .scrollBounceBehavior(.basedOnSize)
        .background(header)
    }

    private func chip(_ title: String, count: Int, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title).font(.label(14, relativeTo: .subheadline))
                if count > 0 {
                    Text("\(count)").font(.fact(11)).foregroundStyle(on ? Brand.muted : quiet)
                }
            }
            .lineLimit(1)
            .foregroundStyle(on ? Brand.text : quiet)
            .padding(.horizontal, 10)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
            .background {
                if on { JoinedTab(join: 10).fill(Brand.background).matchedGeometryEffect(id: "chosen", in: chips) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }

    private func title(_ day: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return "Today" }
        if cal.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month())
    }
}

struct LibraryTile: View {
    let clip: Clip
    let device: String?
    @Environment(\.dynamicTypeSize) private var size

    @ScaledMetric(relativeTo: .subheadline) private var height: CGFloat = 112

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
            HStack(spacing: 5) {
                Image(systemName: clip.remote ? "arrow.down.circle" : clip.look.symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(clip.look == .link || clip.remote ? Brand.tint : Brand.muted)
                Text(device ?? (clip.source.isEmpty ? "This iPhone" : clip.source))
                    .font(.read(12, relativeTo: .caption)).lineLimit(1)
                Spacer(minLength: 1)
                if !size.isAccessibilitySize {
                    Text(clip.created, format: .dateTime.hour().minute())
                        .font(.read(11, relativeTo: .caption2)).monospacedDigit().fixedSize()
                }
            }
            .foregroundStyle(Brand.muted)
            .padding(.horizontal, 11).padding(.vertical, 8)
        }
        .frame(height: height)
        .background(Brand.card)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Brand.hairline, lineWidth: 0.7))
        .contentShape(shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(clip.spoken)
        .accessibilityValue([device ?? clip.source, clip.created.formatted(date: .omitted, time: .shortened)].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityHint(clip.remote ? "Gets it from the computer" : "Copies it")
    }

    @ViewBuilder private var content: some View {
        if let path = clip.imagePath, !clip.remote {
            FillThumb(path)
        } else if clip.look == .file || clip.remote {
            Label(clip.names, systemImage: clip.remote ? "arrow.down.circle" : "doc")
                .font(.read(14, relativeTo: .subheadline)).lineLimit(3)
                .foregroundStyle(Brand.text).multilineTextAlignment(.leading)
                .padding(11)
        } else if let link = clip.webPreview {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: link.host)
                    .font(.label(14, relativeTo: .subheadline)).foregroundStyle(Brand.tint)
                    .lineLimit(1).truncationMode(.middle).minimumScaleFactor(0.88)
                if !link.path.isEmpty {
                    Text(verbatim: link.path)
                        .font(.read(13, relativeTo: .footnote)).foregroundStyle(Brand.muted)
                        .lineLimit(2).truncationMode(.middle)
                }
            }.multilineTextAlignment(.leading).padding(.horizontal, 11).padding(.top, 10)
        } else {
            Text(verbatim: clip.text.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(clip.isCodeSnippet ? .fact(13) : .read(15, relativeTo: .subheadline))
                .tracking(clip.isCodeSnippet ? 0 : -0.2)
                .foregroundStyle(Brand.text).lineLimit(3)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 11).padding(.top, 10)
        }
    }
}
