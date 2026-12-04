import SwiftUI

/// Everything ClipBubble keeps, as a grid by day, with search and filters by type and by device.
struct LibraryView: View {
    @EnvironmentObject var model: Model
    @State private var query = ""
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
        ScrollView {
            filters
            if loaded && isEmpty {
                ContentUnavailableView(!query.isEmpty ? "No matches" : all.isEmpty ? "Nothing copied yet" : "Nothing here",
                                       systemImage: look?.symbol ?? "square.grid.2x2",
                                       description: Text(!query.isEmpty ? "Try other words or another filter."
                                                         : all.isEmpty ? "Copy something on a linked computer, or tap Add." : "Try another filter."))
                    .padding(.top, 60)
                    .transition(.opacity)
            }
            grid
            if model.locked > 0 {
                LockedHistory(count: model.locked) { model.paywall = .history }
                    .padding(.horizontal).padding(.bottom, 24)
            }
        }
        .background(Brand.background)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search everything")
        .navigationTitle("Library")
        .navigationBarTitleDisplayMode(.inline)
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
        .onChange(of: look) { withAnimation(.snappy) { regroup() } }
        .onChange(of: from) { withAnimation(.snappy) { regroup() } }
        .navigationDestination(item: $viewing) { ClipDetail(clip: $0) }
        .toast(model.line)
    }

    /// Reads the history off the main thread, then shows it.
    private func fetch() async {
        let q = query, since = Tier.sinceHours
        let (clips, kinds, from) = await Task.detached(priority: .userInitiated) {
            let clips = DB().clips(limit: 5000, query: q.isEmpty ? nil : q, sinceHours: since, preview: true)
            return (clips, Dictionary(grouping: clips, by: \.look).mapValues(\.count), Set(clips.map(\.origin)))
        }.value
        guard !Task.isCancelled, q == query else { return }
        withAnimation(loaded ? .snappy : nil) {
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
        LazyVGrid(columns: [GridItem(.adaptive(minimum: size.isAccessibilitySize ? 300 : 160), spacing: 10)], spacing: 10, pinnedViews: [.sectionHeaders]) {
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
                    Text(title(d.day)).font(.headline.weight(.bold)).fontDesign(.rounded)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                        .background(Brand.background)
                }
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 20)
        .animation(.snappy, value: look)
        .animation(.snappy, value: from)
    }

    /// Devices with something in the library. Names arrive for every device a computer knows, used or not.
    private var sources: [(key: String, value: String)] {
        model.devices.filter { origins.contains($0.key) }.sorted { $0.value < $1.value }
    }

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All", symbol: nil, count: all.count, on: look == nil) { withAnimation(.snappy) { look = nil } }
                ForEach(Look.allCases) { l in
                    chip(l.rawValue, symbol: l.symbol, tint: l.tint, count: counts[l] ?? 0, on: look == l) { withAnimation(.snappy) { look = look == l ? nil : l } }
                }
                Menu {
                    Picker("From", selection: $from) {
                        Text("Everywhere").tag(String?.none)
                        Text("This iPhone").tag(String?.some(""))
                        ForEach(sources, id: \.key) { Text($0.value).tag(String?.some($0.key)) }
                    }
                } label: {
                    Label(from.map { $0.isEmpty ? "This iPhone" : model.devices[$0] ?? "Device" } ?? "From", systemImage: "laptopcomputer.and.iphone")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 13).padding(.vertical, 8)
                        .background(from == nil ? AnyShapeStyle(Brand.card) : AnyShapeStyle(Brand.sky), in: Capsule())
                        .overlay(Capsule().strokeBorder(Brand.hairline, lineWidth: from == nil ? 0.5 : 0))
                        .foregroundStyle(from == nil ? Color.primary : Brand.ink)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    private func chip(_ title: String, symbol: String?, tint: Color = .primary, count: Int, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).foregroundStyle(on ? Brand.ink : tint) }
                Text(title)
                Text("\(count)").foregroundStyle(on ? Brand.ink.opacity(0.6) : .secondary)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 13).padding(.vertical, 8)
            .background {
                // One highlight that slides to the chosen chip.
                if on { Capsule().fill(Brand.sky).matchedGeometryEffect(id: "chosen", in: chips) }
                else { Capsule().fill(Brand.card).overlay(Capsule().strokeBorder(Brand.hairline, lineWidth: 0.5)) }
            }
            .foregroundStyle(on ? Brand.ink : .primary)
        }
        .buttonStyle(Pressable())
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Brand.card.frame(height: 140)
                .overlay(alignment: .topLeading) { content }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Brand.hairline, lineWidth: 0.5))
            let footer = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 4))
            footer {
                HStack(spacing: 4) {
                    Image(systemName: clip.remote ? "icloud.and.arrow.down" : clip.look.symbol).foregroundStyle(clip.remote ? .teal : clip.look.tint)
                    Text(device ?? clip.source).lineLimit(1)
                }
                if !size.isAccessibilitySize { Spacer(minLength: 4) }
                Text(clip.created, format: .dateTime.hour().minute())
            }
            .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 4)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(clip.spoken)
        .accessibilityValue([device ?? clip.source, clip.created.formatted(date: .omitted, time: .shortened)].filter { !$0.isEmpty }.joined(separator: ", "))
    }

    @ViewBuilder private var content: some View {
        if let p = clip.imagePath, !clip.remote {
            FillThumb(p).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if clip.look == .file || clip.remote {
            VStack(spacing: 8) {
                Image(systemName: clip.remote ? "icloud.and.arrow.down" : "doc.fill").font(.largeTitle).foregroundStyle(clip.remote ? .teal : .orange)
                Text(clip.names)
                    .font(.caption).lineLimit(2).multilineTextAlignment(.center)
            }
            .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text(clip.text.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.callout.weight(.medium)).lineLimit(6)
                .foregroundStyle(clip.look == .link ? Brand.tint : .primary)
                .padding(12)
        }
    }
}
