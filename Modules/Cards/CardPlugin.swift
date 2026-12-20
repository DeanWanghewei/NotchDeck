import Foundation
import SwiftUI

/// card-v1 仅描述本地日期与时钟读数，数据源、格式和刷新策略都由宿主固定。
struct CardPlugin: Decodable {
    static let maximumBytes = 64 * 1024

    let id: String
    let version: String
    let rows: [Row]
    var hasTime: Bool { rows.contains { $0.kind == .time || $0.kind == .dateTime } }

    // 默认的 CodingKey 会忽略未知键。保留哨兵，避免旧宿主悄悄忽略未来的能力声明。
    private enum Field: String, CodingKey {
        case schemaVersion, id, version, rows, label, kind, timeZone, unknown

        init?(stringValue: String) {
            self = Self(rawValue: stringValue) ?? .unknown
        }
    }

    private enum Invalid: Error {
        case package, row, identity
    }

    static func decode(_ data: Data, id: String, version: String) throws -> CardPlugin {
        guard data.count <= maximumBytes else { throw Invalid.package }
        let card = try JSONDecoder().decode(Self.self, from: data)
        guard card.id == id, card.version == version else { throw Invalid.identity }
        return card
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        guard Set(fields.allKeys) == [.schemaVersion, .id, .version, .rows],
              try fields.decode(Int.self, forKey: .schemaVersion) == 1 else { throw Invalid.package }
        id = try fields.decode(String.self, forKey: .id)
        version = try fields.decode(String.self, forKey: .version)
        guard PluginCatalog.isValidID(id), PluginVersion(version) != nil else { throw Invalid.package }
        var entries = try fields.nestedUnkeyedContainer(forKey: .rows)
        guard let count = entries.count, (1...12).contains(count) else { throw Invalid.package }
        rows = try (0..<count).map { _ in try entries.decode(Row.self) }
    }

    struct Row: Decodable {
        enum Kind: String, Decodable { case time, date, weekday, dateTime }
        let label: String
        let kind: Kind
        let timeZone: TimeZone

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            guard Set(fields.allKeys) == [.label, .kind, .timeZone] else { throw Invalid.row }
            label = try fields.decode(String.self, forKey: .label)
            kind = try fields.decode(Kind.self, forKey: .kind)
            let zone = try fields.decode(String.self, forKey: .timeZone)
            guard (1...32).contains(label.unicodeScalars.count),
                  label == label.trimmingCharacters(in: .whitespacesAndNewlines),
                  label.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                  (1...64).contains(zone.utf8.count),
                  zone == "UTC" || zone.contains("/"),
                  zone.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                      (48...57).contains($0) || [43, 45, 47, 95].contains($0) }),
                  let timeZone = TimeZone(identifier: zone) else { throw Invalid.row }
            self.timeZone = timeZone
        }

        func value(at date: Date, showSeconds: Bool) -> String {
            switch kind {
            case .time:
                return TimeFormat.string(date, style: showSeconds ? .time : .minuteTime, timeZone: timeZone)
            case .date:
                return TimeFormat.string(date, style: .date, timeZone: timeZone)
            case .weekday:
                return TimeFormat.weekday(date, timeZone: timeZone)
            case .dateTime:
                if showSeconds { return TimeFormat.string(date, style: .dateTime, timeZone: timeZone) }
                return TimeFormat.string(date, style: .date, timeZone: timeZone) + " " +
                    TimeFormat.string(date, style: .minuteTime, timeZone: timeZone)
            }
        }
    }

    func makeBox(listing: PluginListing, settings: SettingsStore) -> ModuleBox {
        let descriptor = ModuleDescriptor(id: id, title: listing.name, systemImage: listing.systemImage,
                                          summary: listing.summary)
        return ModuleBox(CardPluginModule(card: self, settings: settings), descriptor: descriptor)
    }
}

struct CardPluginPreferences: Codable, Equatable {
    var showSeconds = false
}

final class CardPluginModule: NotchModule {
    static let descriptor = ModuleDescriptor(id: "card", title: "信息卡", systemImage: "clock",
                                             summary: "按指定时区展示日期与时间")
    let card: CardPlugin
    let preferences: ModulePreferences<CardPluginPreferences>
    private var running = false
    @Published private var expanded = false

    init(card: CardPlugin, settings: SettingsStore) {
        self.card = card
        preferences = settings.modulePreferences(for: card.id, default: CardPluginPreferences())
    }

    func start() { running = true }
    func stop() {
        panelDidCollapse()
        running = false
    }

    func panelDidExpand() {
        if running && !expanded { expanded = true }
    }

    func panelDidCollapse() {
        if expanded { expanded = false }
    }

    var refreshInterval: TimeInterval? {
        guard expanded else { return nil }
        return card.hasTime && preferences.value.showSeconds ? 1 : 60
    }

    func content() -> some View { CardPluginView(module: self, preferences: preferences) }
    func settingsContent() -> some View { CardPluginSettingsView(card: card, preferences: preferences) }
}
