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
    func observe(_ o: ScanObservation, kinds: Set<ScanKind>, now: Double, protected: Set<UUID>, voting: Set<UUID>) -> (ScanField, Record)? {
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
