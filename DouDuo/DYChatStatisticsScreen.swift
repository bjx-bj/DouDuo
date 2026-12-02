import SwiftUI

/// 按需读取当前账号的聊天记录；不在打开设置时后台抓取。
@MainActor
final class DYChatStatisticsModel: ObservableObject {
    struct Record: Identifiable {
        let conversationID: String
        let conversationName: String
        let message: DYIMMessage
        var id: String { conversationID + "/" + message.id }
    }
    @Published var records: [Record] = []
    @Published var progress = "尚未读取"
    @Published var loading = false
    @Published var exportURL: URL?
    @Published var error: String?
    @Published var truncated = false
    private var task: Task<Void, Never>?
    private(set) var scope = ""

    var sent: Int { records.filter { $0.message.sender == DYNativeIM.shared.selfUID }.count }
    var received: Int { records.count - sent }
    var daily: [Date: Int] {
        Dictionary(records.map { (Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double($0.message.createdMS) / 1000)), 1) },
                   uniquingKeysWith: +)
    }
    var hourly: [Int] {
        var result = Array(repeating: 0, count: 24)
        for r in records {
            let date = Date(timeIntervalSince1970: Double(r.message.createdMS) / 1000)
            result[Calendar.current.component(.hour, from: date)] += 1
        }
        return result
    }
    var topConversations: [(String, Int)] {
        Dictionary(records.map { ($0.conversationName, 1) }, uniquingKeysWith: +)
            .sorted { $0.value > $1.value }.prefix(8).map { ($0.key, $0.value) }
    }

    func cancel() { task?.cancel(); task = nil; loading = false }
    func scan() {
        cancel()
        records = []; exportURL = nil; error = nil; truncated = false
        loading = true; progress = "读取会话列表…"
        scope = DYMessageCache.shared.accountScope
        task = Task {
            defer { loading = false; task = nil }
            do {
                let conversations = try await DYNativeIM.shared.loadConversations(maxPages: 20)
                let selected = Array(conversations.prefix(100))
                if conversations.count > selected.count { truncated = true }
                for (i, c) in selected.enumerated() {
                    guard !Task.isCancelled, DYMessageCache.shared.accountScope == scope else {
                        records = []; error = "读取已取消或登录账号已变化"; return
                    }
                    progress = "读取会话 \(i + 1)/\(selected.count)：已获取 \(records.count) 条"
                    var cursor: UInt64 = 0
                    var seen = Set<String>()
                    for pageIndex in 0..<20 {
                        guard !Task.isCancelled else { return }
                        let page = try await DYNativeIM.shared.messagePage(c, before: cursor, limit: 100)
                        for m in page.messages where m.serverID > 0 && m.visible(to: DYNativeIM.shared.selfUID) && seen.insert(m.id).inserted {
                            records.append(Record(conversationID: c.id, conversationName: c.name.isEmpty ? c.id : c.name, message: m))
                        }
                        let next = page.messages.map(\.index).filter { $0 > 0 }.min() ?? page.next
                        if !page.hasMore || next == 0 || (cursor > 0 && next >= cursor) { break }
                        if pageIndex == 19 { truncated = true }
                        cursor = next
                    }
                }
                progress = "读取完成：\(records.count) 条消息，\(selected.count) 个会话"
            } catch {
                self.error = "读取中断：\(error.localizedDescription)；当前显示已获取的记录"
            }
        }
    }

    func makeCSV() {
        guard !records.isEmpty, !loading else { return }
        func cell(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        var lines = ["conversation_id,conversation_name,message_id,time,sender_id,type,content_json"]
        let formatter = ISO8601DateFormatter()
        for r in records {
            let m = r.message
            let date = formatter.string(from: Date(timeIntervalSince1970: Double(m.createdMS) / 1000))
            lines.append([r.conversationID, r.conversationName, m.id, date, String(m.sender), String(m.type), m.content]
                .map(cell).joined(separator: ","))
        }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("DouDuo-chat-\(UUID().uuidString).csv")
        do {
            try lines.joined(separator: "\r\n").write(to: destination, atomically: true, encoding: .utf8)
            exportURL = destination
        } catch { self.error = "导出失败：\(error.localizedDescription)" }
    }
}

struct DYChatStatisticsScreen: View {
    @StateObject private var model = DYChatStatisticsModel()
    private let calendar = Calendar.current

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Button(model.loading ? "读取中…" : "读取聊天记录") { model.scan() }
                        .disabled(model.loading)
                    if model.loading { Button("取消") { model.cancel() } }
                    Spacer()
                    if let url = model.exportURL { ShareLink("分享 CSV", item: url) }
                    else { Button("生成 CSV") { model.makeCSV() }.disabled(model.records.isEmpty || model.loading) }
                }
                Text(model.progress).font(.footnote).foregroundStyle(.secondary)
                if let error = model.error { Text(error).font(.footnote).foregroundStyle(.red) }
                if model.truncated { Text("记录较多：最多读取 100 个会话、每个会话 20 页；以下统计和导出仅覆盖已读取部分。")
                    .font(.footnote).foregroundStyle(.orange) }
                if !model.records.isEmpty {
                    HStack {
                        stat("消息", model.records.count)
                        stat("我发送", model.sent)
                        stat("我收到", model.received)
                    }
                    Text("最近一年聊天热力图").font(.headline)
                    heatmap
                    Text("24 小时活跃分布").font(.headline)
                    hourChart
                    Text("消息最多的会话").font(.headline)
                    ForEach(Array(model.topConversations.enumerated()), id: \.offset) { entry in
                        HStack { Text(entry.element.0).lineLimit(1); Spacer(); Text("\(entry.element.1)").monospacedDigit() }
                    }
                }
                Text("仅统计本次从当前登录账号成功读取的可见消息。服务端已撤回、尚未读取或超出读取上限的消息不计入；CSV 包含原始消息内容，请自行保管。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding()
        }
        .navigationTitle("聊天记录统计")
        .onDisappear { model.cancel() }
        .accessibilityIdentifier("settings.dm.statistics.screen")
    }

    private func stat(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text("\(value)").font(.title3.bold()).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heatmap: some View {
        let today = calendar.startOfDay(for: Date())
        let counts = model.daily
        let days = (0..<364).compactMap { calendar.date(byAdding: .day, value: $0 - 363, to: today) }
        let maxCount = max(1, counts.values.max() ?? 1)
        return ScrollView(.horizontal) {
            LazyHGrid(rows: Array(repeating: GridItem(.fixed(12), spacing: 3), count: 7), spacing: 3) {
                ForEach(days, id: \.self) { day in
                    let n = counts[day] ?? 0
                    RoundedRectangle(cornerRadius: 2)
                        .fill(n == 0 ? Color(.tertiarySystemFill) : Color.green.opacity(0.25 + 0.75 * Double(n) / Double(maxCount)))
                        .frame(width: 12, height: 12)
                        .accessibilityLabel("\(day.formatted(date: .abbreviated, time: .omitted))：\(n) 条")
                }
            }
            .frame(height: 7 * 12 + 6 * 3)
        }
    }

    private var hourChart: some View {
        let counts = model.hourly
        let maxCount = max(1, counts.max() ?? 1)
        return HStack(alignment: .bottom, spacing: 3) {
            ForEach(0..<24, id: \.self) { hour in
                VStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 2).fill(.teal)
                        .frame(height: max(2, 90 * CGFloat(counts[hour]) / CGFloat(maxCount)))
                    if hour.isMultiple(of: 6) { Text("\(hour)").font(.caption2) }
                    else { Text(" ").font(.caption2) }
                }
                .accessibilityLabel("\(hour) 点：\(counts[hour]) 条")
                .frame(maxWidth: .infinity)
            }
        }
        .frame(height: 110, alignment: .bottom)
    }
}
