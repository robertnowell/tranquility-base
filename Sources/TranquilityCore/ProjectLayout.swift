import Foundation

/// Pinned folders first in saved manual order. The remaining folders and
/// individual agents share activity order (11 Dec 2026). A folder takes its
/// newest member's time. Lamp urgency affects its collapsed indicator only.
public enum ProjectLayout {

    public enum Line: Equatable, Sendable {
        /// A folder's header. `lamp`, `hollow` and `lit` describe its members
        /// when it is collapsed; an open folder's header wears no lamp, its
        /// rows do.
        case header(ProjectBook.Folder, lamp: Lamp?, hollow: Bool, lit: Int, members: Int)
        /// A row, and the folder it is drawn inside (nil when loose).
        case row(SessionRow, folder: String?)

        public var row: SessionRow? {
            if case let .row(row, _) = self { return row }
            return nil
        }
        public var folder: ProjectBook.Folder? {
            if case let .header(folder, _, _, _, _) = self { return folder }
            return nil
        }
    }

    public static func lines(_ shown: [SessionRow], book: ProjectBook,
                             origin: (String) -> String = { $0 }) -> [Line] {
        let groups = arrange(shown, book: book, origin: origin)
        var lines: [Line] = []
        for entry in groups.entries {
            guard case let .folder(folder, rows) = entry else {
                lines += entry.rows.map { .row($0, folder: nil) }
                continue
            }
            let group = (folder: folder, rows: rows)
            let lit = SessionRow.quietRowsLast(group.rows.filter { $0.lamp.isLit })
            if group.folder.collapsed {
                let lamp = lit.first?.lamp
                // Hollow when every member wearing this lamp has been heard:
                // the same test GridRowView applies to each row.
                let hollow = lamp.map { lamp in
                    lamp.asksForYou && !lit.contains { $0.lamp == lamp && !$0.hollowLamp }
                } ?? false
                lines.append(.header(group.folder, lamp: lamp, hollow: hollow,
                                     lit: lit.count, members: group.rows.count))
            } else {
                lines.append(.header(group.folder, lamp: nil, hollow: false, lit: lit.count,
                                     members: group.rows.count))
                lines += group.rows.map { .row($0, folder: group.folder.id) }
            }
        }
        return lines
    }

    public enum Entry: Equatable, Sendable {
        case folder(ProjectBook.Folder, [SessionRow])
        case agent(SessionRow)
        public var rows: [SessionRow] {
            switch self {
            case let .folder(_, rows): return rows
            case let .agent(row): return [row]
            }
        }
        var latest: Date? { rows.compactMap(\.lastActivity).max() }
        var pinned: Bool {
            if case let .folder(folder, _) = self { return folder.pinned }
            return false
        }
    }

    public struct Arrangement: Equatable, Sendable {
        public var entries: [Entry]
        public var rows: [SessionRow] { entries.flatMap(\.rows) }
        public var folders: [(folder: ProjectBook.Folder, rows: [SessionRow])] {
            entries.compactMap { if case let .folder(folder, rows) = $0 { return (folder, rows) }; return nil }
        }
        public var loose: [SessionRow] {
            entries.compactMap { if case let .agent(row) = $0 { return row }; return nil }
        }
    }

    /// Stable ties retain incoming order. Unknown times follow dated rows.
    public static func recent(_ rows: [SessionRow]) -> [SessionRow] {
        rows.enumerated().sorted {
            let a = $0.element.lastActivity ?? .distantPast
            let b = $1.element.lastActivity ?? .distantPast
            return a == b ? $0.offset < $1.offset : a > b
        }.map(\.element)
    }

    public static func arrange(_ shown: [SessionRow], book: ProjectBook,
                               origin: (String) -> String = { $0 }) -> Arrangement {
        var byFolder: [String: [SessionRow]] = [:]
        var loose: [SessionRow] = []
        for row in shown {
            if let folder = book.folder(of: row.id, origin: origin) {
                byFolder[folder.id, default: []].append(row)
            } else {
                loose.append(row)
            }
        }
        let present: [Entry] = book.folders.compactMap { folder in
            guard let rows = byFolder[folder.id], !rows.isEmpty else { return nil }
            return .folder(folder, recent(rows))
        }
        let pins = present.filter(\.pinned)
        let moving = (present.filter { !$0.pinned } + loose.map(Entry.agent)).enumerated().sorted {
            let a = $0.element.latest ?? .distantPast, b = $1.element.latest ?? .distantPast
            return a == b ? $0.offset < $1.offset : a > b
        }.map(\.element)
        return Arrangement(entries: pins + moving)
    }

    /// Lamp-off history remains in its existing flat section below the active list.
    public static func gridRows(_ rows: [SessionRow], book: ProjectBook,
                                origin: (String) -> String = { $0 }) -> [SessionRow] {
        arrange(SessionRow.onRows(rows), book: book, origin: origin).rows
    }

    /// Header count, for the panel's height budget: a header is shorter than
    /// a row but not free.
    public static func headerCount(_ shown: [SessionRow], book: ProjectBook,
                                   origin: (String) -> String = { $0 }) -> Int {
        arrange(shown, book: book, origin: origin).folders.count
    }
}
