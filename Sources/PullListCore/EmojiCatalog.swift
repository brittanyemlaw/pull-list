import Foundation

enum EmojiCatalog {
    struct Group: Identifiable {
        let id: String
        let symbol: String
        let emoji: [Entry]
    }

    struct Entry: Identifiable, Hashable {
        let id: String
        let character: String
        let keywords: [String]

        func matches(_ needle: String) -> Bool {
            keywords.contains { $0.contains(needle) }
        }
    }

    private static let buckets: [(id: String, symbol: String, ranges: [ClosedRange<UInt32>])] = [
        ("faces & people", "face.smiling", [
            0x1F440...0x1F487, 0x1F5E3...0x1F5E3, 0x1F600...0x1F64F,
            0x1F90C...0x1F93E, 0x1F9B5...0x1F9BB, 0x1F9D0...0x1F9DF,
            0x1FAC0...0x1FAC5, 0x1FAF0...0x1FAF8,
        ]),
        ("nature & food", "leaf", [
            0x1F32D...0x1F37F, 0x1F330...0x1F343, 0x1F400...0x1F43F,
            0x1F940...0x1F9AE, 0x1F9C0...0x1F9CF, 0x1FA90...0x1FABF,
        ]),
        ("symbols & marks", "number", [
            0x00A9...0x303F, 0x1F170...0x1F2FF, 0x1F500...0x1F53F,
            0x1F7E0...0x1F7F0,
        ]),
    ]

    private static let aliases: [String: [String]] = [
        "🐞": ["ladybug", "ladybird", "bug"],
        "🐛": ["bug", "caterpillar"],
        "💩": ["poop", "poo", "crap"],
        "👍": ["thumbs up", "lgtm", "approve"],
        "👎": ["thumbs down", "nope"],
        "🚢": ["ship", "shipit", "release"],
        "🚀": ["ship", "launch", "deploy"],
        "🔀": ["merge", "shuffle"],
        "🧹": ["cleanup", "chore", "broom"],
        "🩹": ["bandaid", "patch", "hotfix"],
        "🔥": ["hot", "urgent", "burn"],
        "🧪": ["test", "experiment", "flaky"],
        "🔐": ["security", "secret", "auth"],
        "📊": ["metrics", "dashboard", "chart"],
        "⏳": ["waiting", "blocked", "slow"],
        "🙈": ["see no evil", "oops"],
        "🤦": ["facepalm"],
        "🎉": ["party", "celebrate", "shipped"],
        "🫠": ["melting", "overwhelmed"],
        "🏴‍☠️": ["pirate", "flag", "jolly roger", "yarr"],
        "🗡️": ["sword", "blade"],
    ]

    private static let sequences: [(String, [String])] = [
        ("🏴‍☠️", ["pirate flag", "jolly roger"]),
        ("🏳️‍🌈", ["rainbow flag", "pride", "lgbt"]),
        ("🏳️‍⚧️", ["transgender flag", "trans", "pride"]),
        ("❤️‍🔥", ["heart on fire", "burning heart"]),
        ("❤️‍🩹", ["mending heart", "healing"]),
        ("😶‍🌫️", ["face in clouds", "foggy"]),
        ("😮‍💨", ["face exhaling", "sigh", "relief"]),
        ("😵‍💫", ["face with spiral eyes", "dizzy", "confused"]),
        ("🙂‍↔️", ["head shaking horizontally", "no"]),
        ("🙂‍↕️", ["head shaking vertically", "yes"]),
        ("⛓️‍💥", ["broken chain", "unlinked"]),
        ("👁️‍🗨️", ["eye in speech bubble", "witness"]),
        ("🐻‍❄️", ["polar bear", "bear"]),
        ("🐈‍⬛", ["black cat", "cat"]),
        ("🧑‍💻", ["technologist", "developer", "coder"]),
        ("👩‍💻", ["woman technologist", "developer", "coder"]),
        ("👨‍💻", ["man technologist", "developer", "coder"]),
        ("🧑‍🚀", ["astronaut", "space"]),
        ("🧑‍🔬", ["scientist", "research"]),
        ("🧑‍🚒", ["firefighter", "incident", "oncall"]),
        ("🧑‍🍳", ["cook", "chef"]),
        ("🧑‍🌾", ["farmer"]),
        ("🧑‍🏫", ["teacher", "docs"]),
        ("🧑‍⚕️", ["health worker", "doctor"]),
        ("🧑‍⚖️", ["judge", "review"]),
        ("🧑‍🔧", ["mechanic", "fix", "maintenance"]),
        ("🧑‍🎨", ["artist", "design"]),
        ("🧑‍✈️", ["pilot"]),
        ("🧑‍🎤", ["singer", "rockstar"]),
        ("🕵️‍♀️", ["woman detective", "investigate", "debug"]),
        ("🕵️‍♂️", ["man detective", "investigate", "debug"]),
        ("🦸‍♀️", ["woman superhero", "hero"]),
        ("🦸‍♂️", ["man superhero", "hero"]),
        ("🦹‍♀️", ["woman supervillain", "villain"]),
        ("🧙‍♀️", ["woman mage", "wizard", "magic"]),
        ("🧙‍♂️", ["man mage", "wizard", "magic"]),
        ("🧛‍♀️", ["woman vampire"]),
        ("🧟‍♂️", ["man zombie", "stale", "undead"]),
        ("🧑‍🤝‍🧑", ["people holding hands", "pair"]),
        ("👩‍👩‍👧", ["family"]),
        ("👨‍👩‍👦", ["family"]),
    ]

    static let groups: [Group] = {
        var seen = Set<String>()
        var collected: [String: [Entry]] = [:]

        func add(_ character: String, _ keywords: [String], to bucket: String) {
            guard seen.insert(character).inserted else { return }
            let extra = (aliases[character] ?? []) + EmojiKeywords.lookup(character)
            collected[bucket, default: []].append(
                Entry(id: character, character: character, keywords: keywords + extra)
            )
        }

        for (flag, keywords) in sequences {
            add(flag, keywords, to: "sequences & flags")
        }

        for region in Locale.Region.isoRegions where region.identifier.count == 2 {
            let scalars = region.identifier.unicodeScalars.compactMap {
                Unicode.Scalar(0x1F1E6 + ($0.value - 65))
            }
            guard scalars.count == 2 else { continue }
            let flag = String(String.UnicodeScalarView(scalars))
            let name = Locale.current.localizedString(forRegionCode: region.identifier) ?? region.identifier
            add(flag, ["\(name.lowercased()) flag", region.identifier.lowercased()], to: "sequences & flags")
        }

        for value in UInt32(0x00A9)...UInt32(0x1FAFF) {
            guard let scalar = Unicode.Scalar(value),
                  scalar.properties.isEmoji,
                  !scalar.properties.isEmojiModifier,
                  !(0x1F1E6...0x1F1FF).contains(value),
                  let name = scalar.properties.name
            else { continue }
            let character = scalar.properties.isEmojiPresentation ? String(scalar) : String(scalar) + "\u{FE0F}"
            let bucket = buckets.first { $0.ranges.contains { $0.contains(value) } }?.id ?? "everything else"
            add(character, [name.lowercased()], to: bucket)
        }

        let order = buckets.map(\.id) + ["sequences & flags", "everything else"]
        var symbols = Dictionary(uniqueKeysWithValues: buckets.map { ($0.id, $0.symbol) })
        symbols["sequences & flags"] = "flag"
        symbols["everything else"] = "ellipsis"
        return order.compactMap { id in
            guard let entries = collected[id], !entries.isEmpty else { return nil }
            return Group(id: id, symbol: symbols[id] ?? "ellipsis", emoji: entries)
        }
    }()

    static func search(_ term: String) -> [Entry] {
        let needle = term.lowercased().trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return [] }
        return groups.flatMap(\.emoji).filter { $0.matches(needle) }
    }
}
