import Foundation
import CoreGraphics

public enum FieldRisk: String, Hashable { case incompleteExtension, ambiguous, privacy, clipped }
public struct ScanField {
    // Observation-local row identity. The estimated split is only used for aiming.
    var sharedStart:Int?
    var sharedEnd:(row:Int,x:CGFloat)?
    var partitionSource:Int?
    var partitionIndex:Int?
    // Matching weak evidence can preserve a live vote, but never contributes one.
    var uncertainPrivacyKey: String?
    var recoveredMask = false
    public let anchor: CGRect
    public let box: CGRect
    public let candidates: [ScanCandidate]
    public let risks: Set<FieldRisk>
    public let baseHint: String
    public let interior: Bool
    public let privacyOnly: Bool
    public init(anchor: CGRect, box: CGRect, candidates: [ScanCandidate], risks: Set<FieldRisk> = [], baseHint: String = "", interior: Bool = false, privacyOnly: Bool = false) {
        self.anchor = anchor; self.box = box; self.candidates = candidates; self.risks = risks
        self.baseHint = baseHint; self.interior = interior; self.privacyOnly = privacyOnly
    }
}
public struct FieldRetry {
    public let id: UUID
    public let revision: UInt64
    public let box: CGRect
}


// 只比较同列相邻的独立号码行。已折行的字段沿用解析器的完整边界。
enum PhoneLayout {
    // 判断能否省略一次检测比判断离场更严格，局部变化也必须回到全框。
    static func stable(_ scene: SceneFingerprint, _ previous: SceneFingerprint) -> Bool {
        let count = scene.values.count
        guard count > 0, previous.values.count == count else { return false }
        var total = 0.0
        for (a,b) in zip(scene.values, previous.values) {
            let delta = abs(a-b)
            guard delta <= 0.12 else { return false }
            total += delta
        }
        return total <= 0.025 * Double(count)
    }

    static func adjacent(_ a: CGRect, _ b: CGRect) -> Bool {
        let h = max(a.height, b.height)
        let gap = abs(a.midY - b.midY)
        return h > 0 && min(a.height,b.height) >= h * 0.45 &&
            gap >= min(a.height,b.height) * 0.55 && gap <= h * 1.9 &&
            abs(a.minX - b.minX) <= h &&
            min(a.maxX,b.maxX) - max(a.minX,b.minX) >= min(a.width,b.width) * 0.65
    }

    static func backup(_ text: String) -> Bool {
        text.prefix(while: { !$0.isNumber }).contains("备用")
    }

    // 掩码行不能发起补读。只允许单个号码字段，分隔符右边的数字不能移入主号。
    struct NumberRow {
        let base: String
        let suffix: String?
        let backup: Bool
        init?(_ text: String) {
            let value = text.filter { !$0.isWhitespace }
            guard let first = value.firstIndex(where: { $0.isNumber }),
                  !value.contains(where: { "*＊×^•".contains($0) }) else { return nil }
            let body = value[first...]
            let digits = body.prefix(while: { $0.isNumber })
            guard digits.first == "1", (8...15).contains(digits.count) else { return nil }
            let tail = body.dropFirst(digits.count)
            if tail.isEmpty {
                base = String(digits.prefix(11))
                suffix = digits.count > 11 ? String(digits.dropFirst(11)) : nil
            } else {
                let separator = tail.prefix(while: { !$0.isNumber })
                let ext = tail.dropFirst(separator.count)
                guard digits.count <= 11, ["转","专","分机","-","_",",","，",".","。"].contains(String(separator)),
                      ext.count <= 4, ext.allSatisfy({ $0.isNumber }) else { return nil }
                base = String(digits)
                suffix = String(ext)
            }
            backup = PhoneLayout.backup(text)
        }
        var complete: Bool {
            base.count == 11 && base.dropFirst().first.map { $0 >= "3" && $0 <= "9" } == true &&
                (suffix.map { (3...4).contains($0.count) } ?? true)
        }
        func accepts(_ other: NumberRow) -> Bool {
            guard !complete, other.complete, (suffix == nil) == (other.suffix == nil) else { return false }
            func preserves(_ before: String, _ after: String) -> Bool {
                var remaining = before[...]
                for digit in after where remaining.first == digit { remaining.removeFirst() }
                return remaining.isEmpty
            }
            return preserves(base, other.base) && preserves(suffix ?? "", other.suffix ?? "")
        }
    }

    // 热敏小票行末折回左边缘。只使用相邻两段原始数字，不从地址中提取楼号。
    struct Wrap {
        let head: Int
        let tail: Int
        let number: String
        let duplicate: Bool
        let headScore: Double
        let retryTail: Bool
        let retryHead: Bool
        let missingTail: Bool

        // 仅允许完整、逐位可信的原始读数走两帧确认。地址中的楼号不参与评分。
        func clear(_ lines: [ScanLine]) -> Bool {
            guard !duplicate, !retryHead, !retryTail, headScore >= 0.95, lines[tail].confidence >= 0.95 else { return false }
            let count = number.contains("转") ? lines[head].text.count : number.count - lines[tail].text.count
            return [(lines[head], count), (lines[tail], lines[tail].text.count)].allSatisfy { line, length in
                line.text.count == line.characterConfidences.count &&
                    line.characterConfidences.suffix(length).allSatisfy { $0 >= 0.85 }
            }
        }

        func joined(_ lines: [ScanLine], retry: String? = nil) -> [ScanLine]? {
            let a = lines[head], b = lines[tail]
            var value = number
            if duplicate {
                // 首读已有明确的转接边界；拉宽复读时分隔字可能消失，所有数字仍须逐位相同。
                let expected = String(number.dropLast())
                guard let retry, retry.replacingOccurrences(of: "传", with: "转") == expected ||
                    retry == expected.replacingOccurrences(of: "转", with: "") else { return nil }
            } else if retryHead {
                guard let retry, !retry.contains(where: { "*＊×^•".contains($0) }) else { return nil }
                let digits = retry.reversed().prefix { $0.isASCII && $0.isNumber }.reversed()
                guard String(digits) == String(number.dropLast(b.text.count)) else { return nil }
            } else if retryTail {
                guard let retry, retry.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
                if missingTail {
                    // 必须从原尾行读出完整数字，且首读数字全部按原顺序出现。
                    guard retry.count == b.text.count + 1 else { return nil }
                    var remaining = b.text[...]
                    for digit in retry where remaining.first == digit { remaining.removeFirst() }
                    guard remaining.isEmpty else { return nil }
                    value = String(number.dropLast(b.text.count)) + retry
                } else if retry != b.text { return nil }
            }
            var result = lines
            result[head] = ScanLine(value, confidence: min(headScore, max(b.confidence, 0.60)), box: a.box.union(b.box))
            result.remove(at: tail)
            return result
        }
    }

    static func isWeakExtensionDigit(_ text: String, confidence: Float) -> Bool {
        confidence >= 0.35 && confidence < 0.50 && text.utf8.count == 1 &&
            text.utf8.first.map { (48...57).contains($0) } == true
    }

    static func wrap(_ lines: [ScanLine], slopes: [CGFloat], heights: [CGFloat],
                     phone: Bool, ext: Bool, allowRetry: Bool = false) -> Wrap? {
        guard phone || ext, (2...32).contains(lines.count), heights.count == lines.count, slopes.count == lines.count else { return nil }
        var match: Wrap?
        func validContext(_ s: String) -> Bool {
            s.range(of: #"商品|数量|金额|单价|合计|订单|实付|[*＊×￥¥]"#, options: .regularExpression) == nil
        }
        for (i, a) in lines.enumerated() where abs(slopes[i]) <= 0.60 {
            let text = a.text.trimmingCharacters(in: .whitespaces)
            // 窄体“转”偶尔被读作分机符号 #，只在主号末位重复且必须复读的路径接受。
            let virtual = ext && (text.range(of: #"^1[3-9][0-9]{9,10}转[0-9]{3}$"#, options: .regularExpression) != nil ||
                (allowRetry && text.range(of: #"^1[3-9][0-9]{10}#[0-9]{3}$"#, options: .regularExpression) != nil))
            let prefix = String(text.reversed().prefix(while: { $0.isASCII && $0.isNumber }).reversed())
            let context = String(text.dropLast(prefix.count)).trimmingCharacters(in: .whitespaces)
            guard virtual || (phone && prefix.range(of: #"^1[3-9][0-9]{1,7}$"#, options: .regularExpression) != nil &&
                (context.isEmpty || (context.range(of: #"[\p{Han}]{2}$"#, options: .regularExpression) != nil && validContext(context)))) else { continue }
            // 只有上下文合法、逐字置信度与原文对齐时才剥离地址。
            let scores = a.characterConfidences.suffix(prefix.count)
            let isolated = !virtual && !context.isEmpty && text == a.text &&
                a.characterConfidences.count == text.count && a.confidence >= 0.50
            let headScore = isolated ? scores.reduce(0,+) / Double(prefix.count) : a.confidence
            let retryHead = allowRetry && isolated && headScore < 0.82 && headScore >= 0.70 && a.confidence >= 0.82
            guard headScore >= 0.82 || retryHead else { continue }
            let h = heights[i]
            let expected = virtual ? 1 : 11-prefix.count
            for (j,b) in lines.enumerated() where i != j {
                let missing = allowRetry && !virtual && !context.isEmpty && expected >= 5 &&
                    b.text.count == expected - 1 && headScore >= 0.90
                guard b.text.count == expected || missing else { continue }
                let retryTail = virtual ? b.confidence < 0.60 : missing || b.confidence < 0.85
                guard !(retryHead && retryTail), b.text.allSatisfy({ $0.isASCII && $0.isNumber }),
                      b.confidence >= (virtual ? Double(Float(0.35)) : (allowRetry ? 0.65 : 0.85)),
                      heights[j] >= h * (virtual ? 0.35 : 0.55), heights[j] <= h * 1.55 else { continue }
                guard !a.box.isEmpty, !b.box.isEmpty else { continue }
                let dx = a.box.midX - b.box.midX
                let dy = b.box.midY - a.box.midY
                let gap = dy + slopes[i] * dx
                let left = abs(b.box.minX - a.box.minX)
                var number = prefix + b.text
                var duplicate = false
                if virtual {
                    guard left < h * 0.65, gap >= h * 0.50, gap <= h * 1.45, b.box.width <= h else { continue }
                    duplicate = text.count == 16
                    if duplicate && b.confidence < 0.60 { continue }
                    if duplicate && text[text.index(text.startIndex, offsetBy: 10)] != text[text.index(text.startIndex, offsetBy: 11)] { continue }
                    number = String(text.prefix(11)) + "转" + prefix + b.text
                } else {
                    // 短框的斜率噪声较大，用较长的上行投影。陡斜面单允许两行外接框相交。
                    let steep = abs(slopes[i]) >= 0.30 && prefix.count >= 7 && dy > h && abs(gap) <= 0.70*h
                    guard (gap >= 0.45*h && gap <= 1.60*h) || steep else { continue }
                    if context.isEmpty {
                        guard a.box.minX > b.box.maxX + h, a.confidence >= 0.92 else { continue }
                        let labels = lines.filter { abs($0.box.minX-b.box.minX) < h && $0.box.midY < b.box.midY &&
                            b.box.midY - $0.box.midY < 1.8*h && $0.text.contains(where: { $0.isLetter }) }
                        guard (steep || !labels.isEmpty), labels.allSatisfy({ validContext($0.text) }) else { continue }
                    } else if left > h || a.box.width < b.box.width * 1.5 { continue }
                }
                // 价格、数量等并排列出的列不能作为折回的独立尾行。
                guard !lines.indices.contains(where: { k in
                    k != i && k != j && lines[k].box.minX > b.box.maxX &&
                        abs(lines[k].box.midY - b.box.midY - slopes[i] * (lines[k].box.midX - b.box.midX)) < 0.45*h
                }) else { continue }
                guard match == nil else { return nil }
                match = Wrap(head: i, tail: j, number: number, duplicate: duplicate, headScore: headScore,
                             retryTail: retryTail, retryHead: retryHead, missingTail: missing)
            }
        }
        return match
    }

    static func preferred(_ pairs: [(ScanField, UUID)], lines: [ScanLine]) -> [(ScanField, UUID)] {
        let ordered = pairs.sorted { $0.0.anchor.midY < $1.0.anchor.midY }
        guard let first = ordered.first else { return [] }
        // 共用一行的上下两个折行号码仍按原有瞄准位置区分。
        if ordered.contains(where: { $0.0.sharedStart != nil || $0.0.sharedEnd != nil }) { return pairs }
        // 主行缺位有时不会产生 ScanField，不能让下方完整的备用号直接通过。
        for line in lines {
            guard line.box.midY < first.0.anchor.midY, adjacent(line.box, first.0.anchor),
                  let number = NumberRow(line.text), !number.complete, !number.backup else { continue }
            return []
        }
        guard ordered.count > 1, zip(ordered, ordered.dropFirst()).allSatisfy({
            adjacent($0.0.anchor, $1.0.anchor)
        }) else { return pairs }
        func rank(_ field: ScanField) -> Int {
            let backup = lines.contains { $0.box == field.anchor && self.backup($0.text) }
            return (backup ? 2 : 0) + (field.candidates.contains { $0.kind == .virtual } ? 0 : 1)
        }
        // 上方残缺的号码保留给原有风险检查和局部补读，不能被完整备用号覆盖。
        if rank(first.0) < 2 && !first.0.risks.isEmpty { return [first] }
        let clean = ordered.filter { $0.0.risks.isEmpty && !$0.0.candidates.isEmpty }
        if let best = clean.min(by: { rank($0.0) < rank($1.0) }) {
            if ordered.contains(where: {
                $0.0.anchor.midY < best.0.anchor.midY && rank($0.0) < 2 &&
                $0.0.candidates.isEmpty && $0.0.baseHint.count >= 8
            }) { return [] }
            return [best]
        }
        return pairs
    }
}

/// Main-thread owned; field identity is spatial and survives OCR line splitting.
final class FieldTracker {
    struct Record {
        let id: UUID
        var anchor: CGRect
        var hint: String
        var revision: UInt64 = 0
        var risks = Set<FieldRisk>()
        // Confirmation may clear a mask read error, but must never authorize dialing it.
        var restrictedToPrivacy = false
        var recoveredTail: String?
        var needsVirtual = false
        var recovering = false
        var retried = false
        var seen: Double
        var retryBox: CGRect
        var signature = ""
        var cleanSignature = ""
        var cleanCount = 0
        var cleanFrame: UInt64 = 0
        var cleanTime = -Double.infinity
    }
    private var records: [UUID: Record] = [:]
    private(set) var selected: UUID?
    private(set) var invalidated = Set<UUID>()
    private(set) var voteInvalidated = Set<UUID>()
    var count: Int { records.count }
    var performanceMetrics: [String: Any] {
        ["riskCount": records.values.reduce(0) { $0 + $1.risks.count },
         "recoveringCount": records.values.filter { $0.recovering }.count,
         "cleanMax": records.values.map { $0.cleanCount }.max() ?? 0]
    }
    var diagnosticRecords: [[String:Any]] {
        records.values.map { ["id":$0.id.uuidString,"hint":$0.hint,"risks":$0.risks.map(\.rawValue).sorted(),"revision":$0.revision,"recovering":$0.recovering,"needsVirtual":$0.needsVirtual,"anchor":[$0.anchor.minX,$0.anchor.minY,$0.anchor.width,$0.anchor.height],"signature":$0.signature,"cleanConfirmations":$0.cleanCount] }
    }
    func reset() { records.removeAll(); selected = nil; invalidated.removeAll(); voteInvalidated.removeAll() }
    private func possibleOCRError(_ a:String,_ b:String)->Bool {
        let x=Array(a),y=Array(b)
        guard min(x.count,y.count)>=7,abs(x.count-y.count)<=1 else { return false }
        var i=0,j=0,edits=0
        while i<x.count && j<y.count {
            if x[i]==y[j] { i+=1;j+=1;continue }
            edits+=1;if edits>1 { return false }
            if x.count>=y.count { i+=1 };if y.count>=x.count { j+=1 }
        }
        return edits+(x.count-i)+(y.count-j)<=1
    }
    func matches(_ r: Record, _ f: ScanField) -> Bool {
        // A weak mask without a prefix must not lock the next label at this position.
        if let tail = r.recoveredTail, f.baseHint.count == 11, !f.baseHint.hasSuffix(tail) { return false }
        let compatible = r.hint.isEmpty || f.baseHint.isEmpty || r.hint.hasPrefix(f.baseHint) || f.baseHint.hasPrefix(r.hint)
        // Distinct complete main numbers own separate histories, including one-digit differences.
        guard compatible || (!r.risks.isEmpty && min(r.hint.count,f.baseHint.count)<11 && possibleOCRError(r.hint,f.baseHint)) else { return false }
        if r.anchor.isEmpty || f.anchor.isEmpty { return r.hint == f.baseHint && !r.hint.isEmpty }
        let h = max(r.anchor.height, f.anchor.height)
        return abs(r.anchor.midY-f.anchor.midY) <= h*0.8 && abs(r.anchor.minX-f.anchor.minX) <= max(r.anchor.width,f.anchor.width)*0.6
    }
    /// Returns only one field. Unknown center targets are retained, not skipped for a backup.
    func observe(_ o: ScanObservation, kinds: Set<ScanKind>, now: Double, protected: Set<UUID>, voting: Set<UUID>, phoneOrVirtual: Bool = false) -> (ScanField, Record)? {
        invalidated.removeAll(); voteInvalidated.removeAll()
        var pairs: [(ScanField, UUID)] = []
        var used = Set<UUID>()
        var disabledPrivacy:[ScanField]=[]
        var visibleFields=o.fields
        if visibleFields.count>32 {
            let previous=selected.flatMap { records[$0] }
            visibleFields=visibleFields.enumerated().sorted { a,b in
                let ac=previous.map{matches($0,a.element)} ?? false,bc=previous.map{matches($0,b.element)} ?? false
                if ac != bc { return ac }
                let ad=hypot(a.element.box.midX-o.imageBounds.midX,a.element.box.midY-o.imageBounds.midY)
                let bd=hypot(b.element.box.midX-o.imageBounds.midX,b.element.box.midY-o.imageBounds.midY)
                if ad != bd { return ad<bd };return a.offset<b.offset
            }.map { $0.element }
        }
        for f in visibleFields {
            if f.privacyOnly && !kinds.contains(.privacy) { disabledPrivacy.append(f);continue }
            let existing = records.values.filter { !used.contains($0.id) && matches($0,f) }.min { abs($0.anchor.midY-f.anchor.midY) < abs($1.anchor.midY-f.anchor.midY) }
            let id: UUID
            if let record = existing { id = record.id }
            else {
                if records.count >= 32 {
                    let pinned = protected.union(used).union(selected.map { [$0] } ?? [])
                    guard let oldest = records.values.filter({ !pinned.contains($0.id) }).min(by: { $0.seen < $1.seen }) else { continue }
                    records.removeValue(forKey: oldest.id)
                }
                let adjacentRisk=records.values.contains { !$0.risks.isEmpty && min($0.hint.count,f.baseHint.count)<11 && possibleOCRError($0.hint,f.baseHint) && !$0.anchor.isEmpty && !f.anchor.isEmpty && abs($0.anchor.midY-f.anchor.midY)<=max($0.anchor.height,f.anchor.height)*0.8 && abs($0.anchor.minX-f.anchor.minX)<=max($0.anchor.width,f.anchor.width)*0.6 }
                id = UUID(); records[id] = Record(id:id,anchor:f.anchor,hint:f.baseHint,recovering:adjacentRisk,seen:now,retryBox:f.box)
            }
            used.insert(id)
            var r = records[id]!
            r.anchor = f.anchor; r.seen = now; r.retryBox = f.box
            let compatible = r.hint.isEmpty || f.baseHint.isEmpty || r.hint.hasPrefix(f.baseHint) || f.baseHint.hasPrefix(r.hint)
            if compatible && !f.baseHint.isEmpty { r.hint = f.baseHint }
            let signature=f.candidates.map(\.key).sorted().joined(separator:"|")
            if !signature.isEmpty {
                if !r.signature.isEmpty && signature != r.signature {
                    if r.signature.hasPrefix("privacy:") { voteInvalidated.insert(id) }
                    r.revision &+= 1;invalidated.insert(id);r.recovering=true
                }
                r.signature=signature
            }
            if f.recoveredMask { r.restrictedToPrivacy = true }
            if f.privacyOnly, r.restrictedToPrivacy, let value = f.candidates.first?.value {
                r.recoveredTail = String(value.suffix(4))
            }
            if f.risks == [.privacy], f.uncertainPrivacyKey == r.signature, selected == id {
                // Cancel undelivered results. Existing votes still expire on their original schedule.
                invalidated.insert(id)
                r.restrictedToPrivacy = true
                r.recoveredTail = String(r.signature.suffix(4))
            } else if !f.risks.isEmpty {
                if !f.risks.isSubset(of:r.risks) || r.recovering { r.revision &+= 1 }
                r.risks.formUnion(f.risks); r.recovering = false
                r.needsVirtual = r.needsVirtual || f.risks.contains(.incompleteExtension) || f.risks.contains(.ambiguous)
                r.cleanCount=0;r.cleanSignature="";r.cleanFrame=0
                invalidated.insert(id);voteInvalidated.insert(id)
            }
            records[id] = r; pairs.append((f,id))
        }
        // Associate every visible phone first. An independent privacy row must not
        // poison it just because the detector expanded both boxes into each other.
        for f in disabledPrivacy {
            // Retained votes still need risk checks; they are not pinned against eviction.
            for id in Array(records.keys) where id == selected || protected.contains(id) || voting.contains(id) {
                guard var r=records[id] else { continue }
                if let visible=pairs.first(where:{$0.1==id})?.0,let source=f.partitionSource,
                   visible.partitionSource==source,visible.partitionIndex != f.partitionIndex { continue }
                // Spatial overlap after the paper moves does not establish identity.
                if !f.baseHint.isEmpty && !r.hint.isEmpty && !r.hint.hasPrefix(f.baseHint) && !f.baseHint.hasPrefix(r.hint) { continue }
                let rawTail=o.sourceLines.first(where: { !$0.box.isEmpty && abs($0.box.midY-f.anchor.midY)<=min($0.box.height,f.anchor.height)*0.35 })?.text.trimmingCharacters(in:.whitespacesAndNewlines).suffix(4)
                let tail=f.candidates.first(where: { $0.kind == .privacy }).map { String($0.value.suffix(4)) } ?? rawTail.flatMap { $0.count==4 && $0.allSatisfy({ $0 >= "0" && $0 <= "9" }) ? String($0) : nil } ?? ""
                if f.baseHint.isEmpty && tail.isEmpty { continue }
                if !tail.isEmpty && r.hint.count==11 && !r.hint.hasSuffix(tail) { continue }
                guard !r.anchor.isEmpty, !f.anchor.isEmpty,
                      abs(r.anchor.midY-f.anchor.midY)<=max(r.anchor.height,f.anchor.height)*0.8,
                      abs(r.anchor.minX-f.anchor.minX)<=max(r.anchor.width,f.anchor.width)*0.6 else { continue }
                // A missed main line must not let a separate privacy row taint its
                // retained record. Apply the same row check to the last anchor too.
                let anchor=pairs.first(where: { $0.1==id })?.0.anchor ?? r.anchor
                if abs(anchor.midY-f.anchor.midY)>min(anchor.height,f.anchor.height)*0.35 { continue }
                if !r.risks.contains(.privacy) { r.revision &+= 1 }
                r.risks.insert(.privacy);r.recovering=false;r.cleanCount=0;r.cleanSignature="";r.cleanFrame=0
                records[id]=r;invalidated.insert(id);voteInvalidated.insert(id)
            }
        }
        if phoneOrVirtual && !pairs.isEmpty {
            pairs = PhoneLayout.preferred(pairs, lines: o.sourceLines)
            if pairs.isEmpty, let old = selected {
                invalidated.insert(old)
                voteInvalidated.insert(old)
                selected = nil
            }
        }
        guard !pairs.isEmpty else { return nil }
        // Choose between complete independent fields after parsing, not before it.
        // A risk in the same numeric row still owns its existing cancellation history.
        let complete=pairs.filter { $0.0.risks.isEmpty && $0.0.candidates.contains { kinds.contains($0.kind) } }
        if !complete.isEmpty {
            let relevant=complete.filter { candidate in !pairs.contains { other in
                !other.0.risks.isEmpty && other.1 != candidate.1 && !other.0.baseHint.isEmpty &&
                (candidate.0.baseHint.hasPrefix(other.0.baseHint) || other.0.baseHint.hasPrefix(candidate.0.baseHint)) &&
                abs(candidate.0.anchor.midY-other.0.anchor.midY)<=min(candidate.0.anchor.height,other.0.anchor.height)*0.35
            } }
            if !relevant.isEmpty { pairs=relevant }
        }
        var chosen: (ScanField, UUID)?
        if pairs.count == 1 { chosen = pairs[0] }
        else if !o.imageBounds.isEmpty {
            let center = CGPoint(x:o.imageBounds.midX,y:o.imageBounds.midY)
            func distance(_ p:(ScanField,UUID)) -> CGFloat { hypot(p.0.anchor.midX-center.x,p.0.box.midY-center.y) }
            let ranked = pairs.sorted { distance($0) < distance($1) }
            let h = max(ranked[0].0.anchor.height, ranked[1].0.anchor.height)
            if distance(ranked[1])-distance(ranked[0]) >= h && !ranked[0].0.box.intersects(ranked[1].0.box) { chosen = ranked[0] }
            if pairs.count == 2, complete.count == 2,
               let split=pairs[0].0.sharedEnd, pairs[1].0.sharedStart == split.row {
                let row=pairs[1].0.anchor
                if abs(center.y-row.midY)>row.height*0.25 {
                    chosen=center.y<row.midY ? pairs[0] : pairs[1]
                } else if abs(center.x-split.x)>row.height*0.25 {
                    chosen=center.x<split.x ? pairs[0] : pairs[1]
                }
            }
            if let current = pairs.first(where: { $0.1 == selected }), current.0.risks.isEmpty { chosen = current }
        }
        guard let value = chosen else {
            if let old=selected { invalidated.insert(old) };selected=nil;return nil
        }
        if let old = selected, old != value.1 {
            invalidated.insert(old)
            if records[old]?.signature.hasPrefix("privacy:") == true { voteInvalidated.insert(old) }
        }
        selected = value.1
        return (value.0,records[value.1]!)
    }
    /// Only consume() calls this, once per distinct frame. Raw/local observations never vote.
    func confirmClean(_ id:UUID, field:ScanField, frame:UInt64, now:Double, required:Int, window:Double) {
        guard var r=records[id], !r.risks.isEmpty, canConfirm(id,field:field) else { return }
        let signature=field.candidates.map(\.key).sorted().joined(separator:"|")
        if r.cleanSignature != signature || r.cleanFrame >= frame || now-r.cleanTime>window { r.cleanCount=0 }
        r.cleanSignature=signature;r.cleanFrame=frame;r.cleanTime=now;r.cleanCount+=1;r.recovering=true
        if r.cleanCount>=required {
            if r.risks.contains(.privacy) { r.restrictedToPrivacy = true }
            r.risks.removeAll()
            r.needsVirtual=false
        }
        records[id]=r
    }
    func canConfirm(_ id:UUID, field:ScanField) -> Bool {
        guard let r=records[id],selected==id,field.risks.isEmpty,!field.candidates.isEmpty else { return false }
        if r.restrictedToPrivacy || r.risks.contains(.privacy) {
            return field.privacyOnly && field.candidates.count == 1 && field.candidates[0].kind == .privacy
        }
        return true
    }
    func didDeliver(_ id:UUID) { guard var r=records[id] else { return };r.recovering=false;r.cleanCount=0;records[id]=r }
    func allows(_ id:UUID, revision:UInt64) -> Bool { guard let r=records[id] else { return false }; return selected == id && r.revision == revision && r.risks.isEmpty }
    func recovering(_ id:UUID?) -> Bool { id.flatMap { records[$0]?.recovering } ?? false }
    func retry() -> FieldRetry? {
        guard let id=selected, let r=records[id], !r.retried, !r.risks.isEmpty, !r.retryBox.isEmpty else { return nil }
        return FieldRetry(id:id,revision:r.revision,box:r.retryBox)
    }
    func reserve(_ retry:FieldRetry) -> Bool {
        guard selected == retry.id, var r=records[retry.id], r.revision == retry.revision, !r.retried else { return false }
        r.retried = true; records[r.id] = r; return true
    }
    func valid(_ retry:FieldRetry) -> Bool { selected == retry.id && records[retry.id]?.revision == retry.revision }
}

/// Admission/deadline budget, not a promise to preempt synchronous ORT.
public final class LocalRetryBudget {
    private var regular: [Double] = []
    private var local: [Double] = []
    public private(set) var disabled = false
    public init() {}
    private func p95(_ values:[Double]) -> Double { values.sorted()[min(values.count-1,Int(ceil(Double(values.count)*0.95))-1)] }
    public func recordRegular(_ ms:Double) { if ms.isFinite && ms>0 { regular.append(ms); regular=Array(regular.suffix(32)) } }
    public func deadline(captured:Double, now:Double, maxAge:Double, thermalAllowed:Bool, newerFrameReady:Bool) -> Double? {
        let available = min(300,maxAge-(now-captured)-50)
        guard !disabled, thermalAllowed, !newerFrameReady, available>0, !regular.isEmpty else { return nil }
        let estimate = local.count >= 3 ? p95(local) : p95(regular)
        guard estimate <= available else { return nil }
        return min(captured+maxAge-50,now+300)
    }
    public func recordLocal(_ ms:Double) { local.append(ms); local=Array(local.suffix(32)); if ms>300 { disabled=true } }
    public func resetSession() { regular.removeAll(); local.removeAll(); disabled=false }
}

/// Dark strokes reaching the frame edge are a clipping risk. A nearby OCR box alone is not.
public enum BoundaryPixels {
    public static func clipped(_ gray:[UInt8], width:Int, height:Int, box:CGRect, includeVertical:Bool = true) -> Bool {
        guard width>4,height>4,gray.count==width*height,!box.isEmpty else { return false }
        let x0=max(0,min(width-1,Int(box.minX))),x1=max(0,min(width-1,Int(ceil(box.maxX))))
        let y0=max(0,min(height-1,Int(box.minY))),y1=max(0,min(height-1,Int(ceil(box.maxY))))
        var samples:[UInt8]=[]
        for y in stride(from:y0,through:y1,by:max(1,(y1-y0)/8)) { for x in stride(from:x0,through:x1,by:max(1,(x1-x0)/8)) { samples.append(gray[y*width+x]) } }
        guard !samples.isEmpty, samples.sorted()[samples.count*3/4]>160 else { return false }
        func run(_ points:[(Int,Int)]) -> Bool { var n=0; for (x,y) in points { n = gray[y*width+x]<100 ? n+1 : 0; if n>=2 { return true } }; return false }
        if x0<=1 && run((y0...y1).map { (0,$0) }) { return true }
        if x1>=width-2 && run((y0...y1).map { (width-1,$0) }) { return true }
        if includeVertical && y0<=1 && run((x0...x1).map { ($0,0) }) { return true }
        if includeVertical && y1>=height-2 && run((x0...x1).map { ($0,height-1) }) { return true }
        return false
    }
}

public extension ScanObservation {
    /// A second pass may clarify a marker, but cannot silently replace visible digits or masks.
    func reconcilingLocal(_ refined:ScanObservation) -> ScanObservation {
        for original in fields where !original.risks.isEmpty {
            guard let current=refined.fields.first(where: { $0.anchor.intersects(original.box) && ($0.baseHint.hasPrefix(original.baseHint) || original.baseHint.hasPrefix($0.baseHint)) }) else { return self }
            if original.risks.contains(.privacy), current.candidates.contains(where: { $0.kind != .privacy }) { return self }
            if original.risks.contains(.incompleteExtension) {
                let raw=sourceLines.filter { $0.box.intersects(original.box) }.sorted { $0.box.minY < $1.box.minY }.map(\.text).joined()
                let numbers=raw.filter { $0 >= "0" && $0 <= "9" }
                let suffix=String(numbers.dropFirst(11))
                if !suffix.isEmpty, let full=current.candidates.first(where: { $0.kind == .virtual }),
                   let ext=full.value.components(separatedBy:"转").last, !ext.hasPrefix(suffix) { return self }
            }
        }
        return refined
    }
}
