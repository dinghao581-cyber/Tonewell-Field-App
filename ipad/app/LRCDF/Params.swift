import Foundation

#if TONEWELL_FIELD
enum FieldToneControls {
    static let exposure = -1.0 ... 1.0  // stops
    static let whiteBalance = -2.0 ... 2.0  // Tonewell units

    static func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}
#else

// Tonewell phase 1 (docs/tonewell/ROADMAP.md): every setting as a parameter in groups → sections → parameters, so the
// panel design (layout A, being redrawn by the design session) can be laid over this structure directly. A parameter
// reads and writes one photo's settings (Studio.Settings); values are Doubles: sliders as shown (e.g. -100…100),
// switches 0 / 1, choices the option's index, hues in degrees. Presets store parameter values by id.

/// One adjustable item.
struct Param: Identifiable {
    enum Kind {
        case slider(min: Double, max: Double, step: Double)    // shown with its number, as the value is stored
        case toggle
        case choice([String])
        case hue                                                // 0…360 degrees (a colour wheel's angle)
    }
    let id: String               // stable: presets and the history refer to it
    let title: String
    let kind: Kind
    let defaultValue: Double
    let get: (Studio.Settings) -> Double
    let set: (inout Studio.Settings, Double) -> Void
    var platforms: Set<String> = ["ios", "macos"]
    /// A default that depends on the settings: the colour wheels start at the chosen look's own split toning.
    var lookDefault: ((Studio.Settings) -> Double)? = nil
    func defaultValue(for s: Studio.Settings) -> Double { lookDefault?(s) ?? defaultValue }

    func clamp(_ v: Double) -> Double {
        switch kind {
        case .slider(let lo, let hi, _): return min(hi, max(lo, v))
        case .toggle: return v >= 0.5 ? 1 : 0
        case .choice(let o): return Double(min(o.count - 1, max(0, Int(v.rounded()))))
        case .hue: return (v.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        }
    }
}

struct ParamSection: Identifiable { let id: String, title: String, params: [Param]
    var common = 4      // shown first; the rest behind "显示全部 N 项" (TONEWELL.md 9.4)
}
struct ParamGroup: Identifiable { let id: String, title: String, sections: [ParamSection]
    var params: [Param] { sections.flatMap(\.params) }
}

enum ParamCatalog {
    /// Tweak sliders run -2…2 in the engine; shown as -100…100.
    private static func tweakSlider(_ id: String, _ title: String, _ kp: WritableKeyPath<Tweak, Double>) -> Param {
        Param(id: id, title: title, kind: .slider(min: -100, max: 100, step: 1), defaultValue: 0,
              get: { $0.tweak[keyPath: kp] * 50 }, set: { $0.tweak[keyPath: kp] = $1 / 50 })
    }
    /// A warp item (ShapeSet.v[name]), 0…100 or -100…100; `top`: its amount at 100.
    private static func warp(_ id: String, _ title: String, _ name: String, both: Bool = false, top: Double = 1) -> Param {
        Param(id: id, title: title, kind: .slider(min: both ? -100 : 0, max: 100, step: 1), defaultValue: 0,
              get: { Double($0.shapes.a(name)) / top * 100 }, set: { s, v in s.shapes.v[name] = v == 0 ? nil : Float(v / 100 * top) })
    }
    private static func shape(_ id: String, _ title: String, _ kp: WritableKeyPath<ShapeSet, Bool>) -> Param {
        Param(id: id, title: title, kind: .toggle, defaultValue: 0,
              get: { $0.shapes[keyPath: kp] ? 1 : 0 }, set: { $0.shapes[keyPath: kp] = $1 >= 0.5 })
    }
    static var looks: [Look] { Look.all }
    /// One wrinkle region, 0…100 (BeautyMix.lines[i] 0…2): LINE_START = what the level does today (stored 1, so the
    /// output is unchanged); below it the fine-line softening fades out in that region (0 = its lines kept); above it the
    /// deep-line pass comes in (100 = deep lines about three quarters fainter, still there).
    static let LINE_START = 35.0
    private static func lineSlider(_ i: Int, _ title: String) -> Param {
        Param(id: "blemish.lines.\(i)", title: title, kind: .slider(min: 0, max: 100, step: 1), defaultValue: LINE_START,
              get: { s in let w = Double(s.mix.lines[i]); return w <= 1 ? w * LINE_START : LINE_START + (w - 1) * (100 - LINE_START) },
              set: { s, v in s.mix.lines[i] = Float(v <= LINE_START ? v / LINE_START : 1 + (v - LINE_START) / (100 - LINE_START)) })
    }
    /// Shown as an absolute amount 0…100 (main session 2026-11-18): 0 = not done, `start` = what the level gives today
    /// (stored multiplier 1, so the output is unchanged), 100 = the most that still looks right (stored `top`). The
    /// multiplier is internal: 0…start maps to 0…1, start…100 to 1…top.
    static func absolute(_ m: Double, start: Double, top: Double) -> Double { m <= 1 ? m * start : start + (m - 1) / (top - 1) * (100 - start) }
    static func multiplier(_ v: Double, start: Double, top: Double) -> Double { v <= start ? v / start : 1 + (v - start) / (100 - start) * (top - 1) }
    /// An item done only on request: 0 = not at all (today's output), 100 = clearly there, still believable.
    /// `both`: -100…100 around 0 (colour temperature, tint, finish).
    private static func extra(_ id: String, _ title: String, _ kp: WritableKeyPath<BeautyMix, Float>, both: Bool = false) -> Param {
        Param(id: id, title: title, kind: .slider(min: both ? -100 : 0, max: 100, step: 1), defaultValue: 0,
              get: { Double($0.mix[keyPath: kp]) * 100 }, set: { $0.mix[keyPath: kp] = Float($1 / 100) })
    }
    private static func mixSlider(_ id: String, _ title: String, _ kp: WritableKeyPath<BeautyMix, Float>, top: Double = 2, start: Double = 50) -> Param {
        Param(id: id, title: title, kind: .slider(min: 0, max: 100, step: 1), defaultValue: start,
              get: { absolute(Double($0.mix[keyPath: kp]), start: start, top: top) },
              set: { $0.mix[keyPath: kp] = Float(multiplier($1, start: start, top: top)) })
    }

    /// The groups in their order. Phase 1 holds what the app does today; later phases add items to these groups and
    /// the new ones (祛瑕, 妆容, 头发, 衣物, 背景).
    /// Rebuilt per language: the names in it are words of the interface.
    static var groups: [ParamGroup] { perLanguage("param.groups") { makeGroups() } }
    private static func makeGroups() -> [ParamGroup] { [
        ParamGroup(id: "tone", title: tr("group.tone"), sections: [
            ParamSection(id: "tone.look", title: tr("section.tone.look"), params: [
                Param(id: "tone.look", title: tr("section.tone.look"), kind: .choice(looks.map(\.title)), defaultValue: Double(looks.firstIndex { $0.id == "a" } ?? 0),
                      get: { s in Double(looks.firstIndex { $0.id == s.look } ?? 0) },
                      set: { s, v in let i = min(looks.count - 1, max(0, Int(v.rounded())))
                             if looks[i].id != s.look { s.look = looks[i].id; s.tweak = s.tweak.starting(at: looks[i]) } }),
            ]),
            ParamSection(id: "tone.basic", title: tr("section.tone.basic"), params: [
                tweakSlider("tone.bright", tr("param.tone.bright"), \.bright),
                tweakSlider("tone.warm", tr("param.tone.warm"), \.warm),
                tweakSlider("tone.tint", tr("param.tone.tint"), \.tint),
                tweakSlider("tone.rich", tr("param.tone.rich"), \.rich),
                tweakSlider("tone.contrast", tr("param.tone.contrast"), \.contrast),
                tweakSlider("tone.highlights", tr("param.tone.highlights"), \.highlights),
                tweakSlider("tone.shadows", tr("param.tone.shadows"), \.shadows),
            ]),
            ParamSection(id: "tone.split", title: tr("section.tone.split"), params: [
                Param(id: "tone.shadowHue", title: tr("param.tone.shadowHue"), kind: .hue, defaultValue: 0,
                      get: { $0.tweak.shadowHue }, set: { $0.tweak.shadowHue = $1 }, lookDefault: { $0.tweak.shadowBaseHue }),
                Param(id: "tone.shadowSat", title: tr("param.tone.shadowSat"), kind: .slider(min: 0, max: 100, step: 1), defaultValue: 0,
                      get: { $0.tweak.shadowSat * 100 }, set: { $0.tweak.shadowSat = $1 / 100 }, lookDefault: { $0.tweak.shadowBaseSat * 100 }),
                Param(id: "tone.highlightHue", title: tr("param.tone.highlightHue"), kind: .hue, defaultValue: 0,
                      get: { $0.tweak.highlightHue }, set: { $0.tweak.highlightHue = $1 }, lookDefault: { $0.tweak.highlightBaseHue }),
                Param(id: "tone.highlightSat", title: tr("param.tone.highlightSat"), kind: .slider(min: 0, max: 100, step: 1), defaultValue: 0,
                      get: { $0.tweak.highlightSat * 100 }, set: { $0.tweak.highlightSat = $1 / 100 }, lookDefault: { $0.tweak.highlightBaseSat * 100 }),
            ]),
            ParamSection(id: "tone.quality", title: tr("section.tone.quality"), params: [
                Param(id: "tone.denoise", title: tr("param.tone.denoise"), kind: .toggle, defaultValue: 0,
                      get: { $0.denoise ? 1 : 0 }, set: { $0.denoise = $1 >= 0.5 }),
            ]),
        ]),
        ParamGroup(id: "skin", title: tr("group.skin"), sections: [
            ParamSection(id: "skin.retouch", title: tr("section.skin.retouch"), params: [
                Param(id: "skin.level", title: tr("param.skin.level"), kind: .choice(BeautyLevel.allCases.map(\.title)),
                      defaultValue: Double(BeautyLevel.allCases.firstIndex(of: .auto)!),
                      get: { Double(BeautyLevel.allCases.firstIndex(of: $0.beauty) ?? 0) },
                      set: { s, v in s.beauty = BeautyLevel.allCases[min(BeautyLevel.allCases.count - 1, max(0, Int(v.rounded())))] }),
                // the level's overall strength (BeautyLevel.strength k): 0 = none, 60 = the level as set, 100 = 1.6 ×
                Param(id: "skin.amount", title: tr("param.skin.amount"), kind: .slider(min: 0, max: 100, step: 1), defaultValue: 60,
                      get: { absolute($0.amount, start: 60, top: 1.6) }, set: { $0.amount = multiplier($1, start: 60, top: 1.6) }),
            ]),
            ParamSection(id: "skin.smooth", title: tr("section.skin.smooth"), params: [
                mixSlider("skin.smooth", tr("param.skin.smooth"), \.smooth, top: 1.5, start: 67),     // "修不是磨": 2 × changed up to 182 levels (main session, 2026-11-18)
                mixSlider("skin.body", tr("param.skin.body"), \.body),
                Param(id: "skin.unify", title: tr("param.skin.unify"), kind: .slider(min: 0, max: 100, step: 1), defaultValue: 0,
                      get: { Double($0.mix.unify) * 100 }, set: { $0.mix.unify = Float($1 / 100) }),
            ]),
            ParamSection(id: "skin.colour", title: tr("section.skin.colour"), params: [
                extra("skin.bright", tr("param.skin.bright"), \.bright), extra("skin.white", tr("param.skin.white"), \.white), extra("skin.rosy", tr("param.skin.rosy"), \.rosy),
                extra("skin.temp", tr("param.skin.temp"), \.temp, both: true), extra("skin.tint", tr("param.skin.tint"), \.tint, both: true),
            ], common: 5),
            ParamSection(id: "skin.finish", title: tr("section.skin.finish"), params: [
                extra("skin.finish", tr("param.skin.finish"), \.finish, both: true),
            ]),
            ParamSection(id: "skin.light", title: tr("section.skin.light"), params: [
                shape("skin.evenLight", tr("param.skin.evenLight"), \.light),
                extra("skin.contour", tr("param.skin.contour"), \.contour),
            ]),
        ]),
        ParamGroup(id: "blemish", title: tr("group.blemish"), sections: [
            ParamSection(id: "blemish.marks", title: tr("section.blemish.marks"), params: [
                mixSlider("blemish.spots", tr("param.blemish.spots"), \.blemish, top: 1.5, start: 67),
                mixSlider("blemish.shine", tr("param.blemish.shine"), \.shine),
            ]),
            ParamSection(id: "blemish.lines", title: tr("section.blemish.lines"), params: [
                mixSlider("blemish.wrinkles", tr("param.blemish.wrinkles"), \.wrinkles),
                lineSlider(3, tr("param.blemish.lines.3")), lineSlider(2, tr("param.blemish.lines.2")),
                lineSlider(0, tr("param.blemish.lines.0")), lineSlider(1, tr("param.blemish.lines.1")), lineSlider(4, tr("param.blemish.lines.4")), lineSlider(5, tr("param.blemish.lines.5")),
            ]),
            ParamSection(id: "blemish.eyes", title: tr("section.blemish.eyes"), params: [
                mixSlider("blemish.undereye", tr("param.blemish.undereye"), \.undereye),
                extra("blemish.bags", tr("param.blemish.bags"), \.bags),
                extra("blemish.aegyo", tr("param.blemish.aegyo"), \.aegyo),
            ]),
        ]),
        ParamGroup(id: "face", title: tr("group.face"), sections: [
            ParamSection(id: "face.shape", title: tr("section.face.shape"), params: [
                warp("face.slimv", tr("param.face.slimv"), "slim", top: 1.4), warp("face.jaw", tr("param.face.jaw"), "jaw"),
                Param(id: "face.dchin", title: tr("param.face.dchin"), kind: .slider(min: 0, max: 100, step: 1), defaultValue: 0,
                      get: { Double($0.shapes.a("dchin")) * 100 },
                      set: { s, v in s.shapes.v["dchin"] = v == 0 ? nil : Float(v / 100); s.mix.chin = Float(v / 100) }),
                warp("face.small", tr("param.face.small"), "small"),
                warp("face.cheek", tr("param.face.cheek"), "cheek"), warp("face.width", tr("param.face.width"), "fwidth", both: true),
                warp("face.chin", tr("param.face.chin"), "chinlen", both: true), warp("face.forehead", tr("param.face.forehead"), "forehead", both: true),
                warp("face.sym", tr("param.face.sym"), "sym"),
            ]),
            ParamSection(id: "face.eyes", title: tr("section.face.eyes"), params: [
                warp("face.eyesv", tr("param.face.eyesv"), "eyes", both: true, top: 1.2), mixSlider("face.brightEyes", tr("param.face.brightEyes"), \.eyes),
                warp("face.eyeh", tr("param.face.eyeh"), "eyeh", both: true), warp("face.eyed", tr("param.face.eyed"), "eyed", both: true),
                warp("face.eyet", tr("param.face.eyet"), "eyet", both: true),
            ]),
            ParamSection(id: "face.brows", title: tr("section.face.brows"), params: [
                warp("face.browh", tr("param.face.browh"), "browh", both: true), warp("face.browd", tr("param.face.browd"), "browd", both: true),
            ]),
            ParamSection(id: "face.nose", title: tr("section.face.nose"), params: [
                warp("face.nosev", tr("param.face.nosev"), "nose", both: true), warp("face.wing", tr("param.face.wing"), "wing", both: true),
                warp("face.bridge", tr("param.face.bridge"), "bridge", both: true), warp("face.noselen", tr("param.face.noselen"), "noselen", both: true),
            ]),
            ParamSection(id: "face.mouth", title: tr("section.face.mouth"), params: [
                warp("face.mouthv", tr("param.face.mouthv"), "mouth", both: true), warp("face.mouthw", tr("param.face.mouthw"), "mouthw", both: true),
                warp("face.mouthy", tr("param.face.mouthy"), "mouthy", both: true), warp("face.smile", tr("param.face.smile"), "smile", both: true),
                mixSlider("face.teeth", tr("param.face.teeth"), \.teeth),
            ], common: 5),
        ]),
        ParamGroup(id: "body", title: tr("group.body"), sections: [
            ParamSection(id: "body.shape", title: tr("group.body"), params: [
                warp("body.waistv", tr("param.body.waistv"), "bwaist"), warp("body.chestv", tr("param.body.chestv"), "bchest"),
                warp("body.legsv", tr("param.body.legsv"), "blegs"), warp("body.thigh", tr("param.body.thigh"), "thigh"),
                warp("body.arms", tr("param.body.arms"), "arms"), warp("body.shoulder", tr("param.body.shoulder"), "shoulder", both: true),
                warp("body.head", tr("param.body.head"), "head"), warp("body.neck", tr("param.body.neck"), "neck"),
            ], common: 4),
        ]),
    ] }

    static var all: [Param] { perLanguage("param.all") { groups.flatMap(\.params) } }
    static func param(_ id: String) -> Param? { all.first { $0.id == id } }

    /// The settings with every parameter at its default (the look as a fresh photo gets it).
    static var defaults: Studio.Settings {
        var s = Studio.Settings(look: "a", tweak: Tweak(), beauty: .auto, amount: 1, shapes: ShapeSet(), denoise: false)
        s.tweak = s.tweak.starting(at: Look.all.first { $0.id == "a" })
        return s
    }
    /// Back to the defaults: one parameter, or every parameter of a group.
    static func reset(_ p: Param, in s: inout Studio.Settings) { p.set(&s, p.defaultValue(for: s)) }
    static func reset(_ g: ParamGroup, in s: inout Studio.Settings) { for p in g.params { reset(p, in: &s) } }
    static func isDefault(_ p: Param, _ s: Studio.Settings) -> Bool { abs(p.get(s) - p.defaultValue(for: s)) < 1e-9 }
}

/// A preset: parameter values by id (only those it sets). The old one-click levels are the built-in ones.
struct Preset: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var values: [String: Double]
    var builtIn = false
    var group: String? = nil     // saved from one group's "＋" (only that group's values); nil = every group

    func apply(to s: inout Studio.Settings) {
        for p in ParamCatalog.all { if let v = values[p.id] { p.set(&s, p.clamp(v)) } }
    }

    /// One per beauty level, as the level buttons did (level + strength as set; the look and tone stay as they are).
    static var builtIns: [Preset] { perLanguage("preset.builtIns") { levelPresets + faceShapes } }
    private static var levelPresets: [Preset] { BeautyLevel.allCases.map { l in
        Preset(id: "level." + l.rawValue, name: l.title,
               values: ["skin.level": Double(BeautyLevel.allCases.firstIndex(of: l)!), "skin.amount": 60], builtIn: true)
    } }

    /// 脸型预设 (五官 group): every outline item is named, so going from one to another leaves nothing behind. Symmetry is not one of them.
    private static var faceShapes: [Preset] {
        let items = ["face.slimv", "face.jaw", "face.dchin", "face.small", "face.cheek", "face.width", "face.chin", "face.forehead"]
        func make(_ id: String, _ name: String, _ v: [String: Double]) -> Preset {
            var all = Dictionary(uniqueKeysWithValues: items.map { ($0, 0.0) }); all.merge(v) { $1 }
            return Preset(id: "shape." + id, name: name, values: all, builtIn: true, group: "face")
        }
        return [make("natural", tr("preset.face.natural"), [:]),
                make("oval", tr("preset.face.oval"), ["face.slimv": 20, "face.jaw": 30, "face.cheek": 20, "face.chin": 8]),
                make("vline", tr("preset.face.vline"), ["face.slimv": 30, "face.jaw": 55, "face.small": 15, "face.cheek": 25, "face.chin": 22]),
                make("young", tr("preset.face.young"), ["face.small": 15, "face.jaw": 15, "face.chin": -25, "face.forehead": 20]),
                make("defined", tr("preset.face.defined"), ["face.jaw": 45, "face.dchin": 25, "face.chin": 12])]
    }

    /// Everything of the current settings, as the user's own preset.
    static func capture(_ name: String, from s: Studio.Settings, group: ParamGroup? = nil) -> Preset {
        var v: [String: Double] = [:]
        for p in group?.params ?? ParamCatalog.all { v[p.id] = p.get(s) }
        return Preset(id: "user." + UUID().uuidString.prefix(8), name: name, values: v, group: group?.id)
    }
    /// Shown in a group's preset menu: the levels in 皮肤, the face shapes in 五官, presets saved from that group, and whole-photo ones everywhere.
    func belongs(to g: ParamGroup) -> Bool { builtIn ? g.id == (group ?? "skin") : (group == nil || group == g.id) }
    /// Every value it sets is what the settings have now.
    func matches(_ s: Studio.Settings, in g: ParamGroup) -> Bool {
        let ids = Set(g.params.map(\.id))
        let mine = values.filter { ids.contains($0.key) }
        return !mine.isEmpty && mine.allSatisfy { k, v in ParamCatalog.param(k).map { abs($0.get(s) - $0.clamp(v)) < 1e-6 } ?? true }
    }
}

/// The user's presets, kept in the app's settings (JSON).
enum PresetStore {
    private static let key = "presets.user"
    static func load() -> [Preset] {
        guard let d = UserDefaults.standard.data(forKey: key), let list = try? JSONDecoder().decode([Preset].self, from: d) else { return [] }
        return list
    }
    static func save(_ list: [Preset]) {
        if let d = try? JSONEncoder().encode(list.filter { !$0.builtIn }) { UserDefaults.standard.set(d, forKey: key) }
    }
}

#endif
