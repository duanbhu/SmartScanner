import Foundation
import CoreGraphics

public enum ScanKind: String, Codable, CaseIterable { case phone, privacy, virtual, barcode, qrcode }
public enum ScanMode: String, Codable { case continuous, singleShot }

/// Immutable session snapshot. Time values use monotonic milliseconds.
public struct ScanSettings {
    public var kinds: Set<ScanKind> = [.phone, .virtual]
    public var mode: ScanMode = .continuous
    public var highConfidence = 0.95
    public var minimumConfidence = 0.50
    public var minimumConfirmations = 3
    public var confirmations: [ScanKind: Int] = [:]
    public var intervalMs = 200.0
    public var windowMs = 2000.0
    public var maxWindowMs = 6000.0
    public var maxFrameAgeMs = 2000.0
    public var lostMs = 800.0
    public var capacity = 32
    public var eventCapacity = 16
    public var lineBreaks = false
    public var phoneLineBreaks: Bool?
    public var extensionLineBreaks: Bool?
    public var secretSheet = false
    public init() {}
    public func hits(_ kind: ScanKind) -> Int { confirmations[kind] ?? minimumConfirmations }
    public func validate() throws {
        guard !kinds.isEmpty, (0...1).contains(highConfidence), (0...highConfidence).contains(minimumConfidence),
              minimumConfirmations >= 2, confirmations.values.allSatisfy({ $0 >= 2 }),
              [intervalMs, windowMs, maxWindowMs, maxFrameAgeMs, lostMs].allSatisfy({ $0.isFinite }),
              intervalMs > 0, windowMs > 0, maxWindowMs >= windowMs, maxFrameAgeMs > 0,
              lostMs >= 0, capacity > 0, eventCapacity > 0,
              kinds.allSatisfy({ Double(hits($0)-1) * intervalMs + 200 <= maxWindowMs }),
              !(kinds.contains(.qrcode) && kinds.contains(where: { [.phone,.privacy,.virtual].contains($0) })),
              !(kinds.contains(.barcode) && kinds.contains(where: { [.phone,.privacy,.virtual].contains($0) })) || secretSheet,
              !secretSheet || (kinds.contains(.barcode) && !kinds.contains(.virtual)) else {
            throw NSError(domain: "SmartScanner.Configuration", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid or unreachable scanner configuration"])
        }
    }
}

public struct ScanLine {
    // Same-frame provenance for independently extracted spans of one OCR box.
    var partitionSource:Int?
    var partitionIndex:Int?
    public let text: String
    public let confidence: Double
    public let box: CGRect
    public let characterConfidences: [Double]
    public let characterPositions: [Double]
    public init(_ text: String, confidence: Double, box: CGRect = .zero, characterConfidences: [Double] = [], characterPositions: [Double] = []) {
        self.text = text; self.confidence = confidence; self.box = box
        self.characterConfidences=characterConfidences; self.characterPositions=characterPositions
    }
}
public struct ScanCandidate {
    public let kind: ScanKind
    public let value: String
    public let confidence: Double
    public let direct: Bool
    public let box: CGRect
    public var key: String { kind.rawValue + ":" + value }
    public init(kind: ScanKind, value: String, confidence: Double, direct: Bool, box: CGRect = .zero) {
        self.kind = kind; self.value = value; self.confidence = confidence; self.direct = direct; self.box = box
    }
}
public struct ScanObservation {
    public let candidates: [ScanCandidate]
    public let extensionBases: Set<String>
    /// Explicit visual evidence, never inferred from a missing OCR result.
    public let sceneChanged: Bool
    public let fields: [ScanField]
    public let sourceLines: [ScanLine]
    public let imageBounds: CGRect
    public let clippedBoxes: [CGRect]
    public var layoutMetrics: [String: Double] = [:]
    public init(candidates: [ScanCandidate], extensionBases: Set<String> = [], sceneChanged: Bool = false,
                fields: [ScanField] = [], sourceLines: [ScanLine] = [], imageBounds: CGRect = .zero, clippedBoxes: [CGRect] = []) {
        self.candidates = candidates; self.extensionBases = extensionBases; self.sceneChanged = sceneChanged
        self.fields = fields; self.sourceLines = sourceLines; self.imageBounds = imageBounds; self.clippedBoxes = clippedBoxes
    }
    public func withSceneChanged(_ changed: Bool) -> ScanObservation {
        var result=ScanObservation(candidates: candidates, extensionBases: extensionBases, sceneChanged: changed, fields: fields,
                        sourceLines: sourceLines, imageBounds: imageBounds, clippedBoxes: clippedBoxes)
        result.layoutMetrics=layoutMetrics
        return result
    }
}
public struct ScanTicket: Equatable {
    public let session: UUID
    public let generation: UInt64
    public let frame: UInt64
    public let capturedMs: Double
}
public struct ScanEvent {
    public let id: UUID
    public let ticket: ScanTicket
    public let candidates: [ScanCandidate]
    public let hits: Int
    public let method: String
    public var fieldID: UUID? = nil
    public var fieldRevision: UInt64 = 0
    var sourceScene: SceneFingerprint? = nil
}

/// Single-owner deterministic state machine. The platform coordinator serializes all calls.
public final class ScanCore {
    public private(set) var settings: ScanSettings
    public private(set) var session = UUID()
    public private(set) var generation: UInt64 = 0
    public private(set) var completed = false
    public private(set) var processingLimited: String?
    public private(set) var effectiveWindowMs = 2000.0
    public var candidateCount: Int { pool.count }
    public var pendingCount: Int { pending.count }
    private struct Vote { let frame: UInt64; let time: Double }
    private struct Entry { var votes: [Vote]; var seen: Double; let fieldID: UUID?; var box: CGRect }
    private var pool: [String: Entry] = [:]
    private var pending: [UUID: ScanEvent] = [:]
    private var deliveredKey: String?
    private var observedKey: String?
    private var decision = "scanning"
    private var lostStart: Double?
    private var lostFrames = 0
    private var hintFrames: [String: Int] = [:]
    private var hintSeen: [String: Double] = [:]
    private var latencies: [Double] = []
    private var gaps: [Double] = []
    private var lastCapture: Double?
    private var lastFrame: UInt64 = 0
    private var nextFrame: UInt64 = 0
    private var referenceScene: SceneFingerprint?
    private let fieldTracker = FieldTracker()
    private var activeField: (ScanField, UUID, UInt64)?
    public var trackedFieldCount: Int { fieldTracker.count }
    /// 可持久化性能摘要：不包含候选值、号码键、字段签名或图像。
    private var confirmationMs=0.0
    private var lastLayoutReason=0
    private var lastInputKinds=Set<ScanKind>()
    var performanceMetrics: [String: Any] {
        var metrics: [String: Any] = ["decision": decision, "voteMax": pool.values.map { $0.votes.count }.max() ?? 0,
            "voteSpanMs": pool.values.map { entry in (entry.votes.last?.time ?? 0) - (entry.votes.first?.time ?? 0) }.max() ?? 0,
            "pendingCount": pending.count, "trackedFieldCount": fieldTracker.count, "generation": generation]
        metrics.merge(fieldTracker.performanceMetrics) { _, new in new }
        metrics["confirmationMs"]=confirmationMs
        let reason:Int
        switch decision {
        case "multipleTargets": reason=8
        case "waitingForConfirmations": reason=10
        case "fieldIncomplete", "recovering":
            reason=lastInputKinds == [.privacy] && !settings.kinds.contains(.privacy) ? 2 : (lastLayoutReason>0 ? lastLayoutReason : 6)
        case "noCandidate":
            reason = !lastInputKinds.isEmpty && lastInputKinds.isDisjoint(with:settings.kinds) ? (lastInputKinds == [.privacy] ? 2 : 9) : (lastLayoutReason>0 ? lastLayoutReason : 1)
        default: reason=0
        }
        metrics["decisionReasonCode"]=reason
        return metrics
    }
    var diagnosticState: [String:Any] {
        ["status":processingLimited ?? "scanning", "decision":decision, "deliveredKey":deliveredKey ?? "", "observedKey":observedKey ?? "", "activeField":activeField?.1.uuidString ?? "", "votes":pool.mapValues { $0.votes.count }, "pending":pending.count, "fields":fieldTracker.diagnosticRecords]
    }
    public init(settings: ScanSettings) throws { try settings.validate(); self.settings = settings }
    public func ticket(capturedMs: Double) -> ScanTicket {
        nextFrame &+= 1
        return ScanTicket(session: session, generation: generation, frame: nextFrame, capturedMs: capturedMs)
    }
    public func accepts(_ ticket: ScanTicket) -> Bool { ticket.session == session && ticket.generation == generation && !completed }
    public func invalidate(resetDelivered: Bool = false, newSession: Bool = false) {
        generation &+= 1; pool.removeAll(); pending.removeAll(); hintFrames.removeAll(); hintSeen.removeAll()
        latencies.removeAll(); gaps.removeAll(); lastCapture = nil; lastFrame = 0; observedKey = nil
        lostStart = nil; lostFrames = 0; processingLimited = nil; decision="scanning"
        if resetDelivered { deliveredKey = nil; completed = false; referenceScene = nil }
        if newSession { session = UUID(); fieldTracker.reset(); activeField = nil; referenceScene = nil }
    }
    public func reset(settings: ScanSettings) throws {
        try settings.validate(); self.settings = settings; invalidate(resetDelivered: true); fieldTracker.reset(); activeField = nil
    }
    public func cleanup(nowMs: Double) {
        for key in Array(pool.keys) {
            pool[key]?.votes.removeAll { nowMs-$0.time > settings.maxWindowMs }
            if pool[key]?.votes.isEmpty == true { pool.removeValue(forKey: key) }
        }
        for base in Array(hintSeen.keys) where nowMs-(hintSeen[base] ?? nowMs) > settings.maxWindowMs { hintSeen.removeValue(forKey: base); hintFrames.removeValue(forKey: base) }
    }
    public func isPending(_ id: UUID) -> Bool { pending[id] != nil }
    public func cancel(_ id: UUID) { pending.removeValue(forKey: id) }
    /// Commit immediately before invoking the host callback, in the same main-thread transaction.
    @discardableResult public func deliver(_ id: UUID) -> ScanEvent? {
        guard let event = pending.removeValue(forKey: id), accepts(event.ticket) else { return nil }
        if let field = event.fieldID, !fieldTracker.allows(field, revision:event.fieldRevision) { return nil }
        // A committed target is a stable reference, unlike each moving OCR observation.
        if let scene=event.sourceScene { referenceScene=scene }
        deliveredKey = Self.key(event.candidates)
        for c in event.candidates { pool.removeValue(forKey:c.key) }
        if let id=event.fieldID { fieldTracker.didDeliver(id) }
        decision="delivered"
        lostStart = nil; lostFrames = 0
        if settings.mode == .singleShot { completed = true; pending.removeAll() }
        return event
    }
    private static func key(_ candidates: [ScanCandidate]) -> String { candidates.map(\.key).sorted().joined(separator: "|") }
    private func p95(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }; return values.sorted()[min(values.count-1, Int(ceil(Double(values.count)*0.95))-1)]
    }
    /// Risks may arrive before a local re-recognition. This stage never casts a vote.
    public func observeRisks(_ o:ScanObservation, ticket:ScanTicket, nowMs:Double) {
        guard accepts(ticket),nowMs>=ticket.capturedMs,nowMs-ticket.capturedMs<=settings.maxFrameAgeMs,!o.fields.isEmpty else { return }
        let pinned=Set(pending.values.compactMap(\.fieldID))
        let voting=Set(pool.values.filter { $0.votes.contains { nowMs-$0.time<=settings.maxWindowMs } }.compactMap(\.fieldID))
        let selection=fieldTracker.observe(o,kinds:settings.kinds,now:nowMs,protected:pinned,voting:voting)
        let revoked=fieldTracker.invalidated
        if !revoked.isEmpty { pending=pending.filter { $0.value.fieldID.map { !revoked.contains($0) } ?? true } }
        let resetVotes=fieldTracker.voteInvalidated
        if !resetVotes.isEmpty { pool=pool.filter { $0.value.fieldID.map { !resetVotes.contains($0) } ?? true } }
        activeField=selection.map { ($0.0,$0.1.id,$0.1.revision) }
    }
    public func retryRequest() -> FieldRetry? { fieldTracker.retry() }
    public func reserveRetry(_ retry:FieldRetry) -> Bool { fieldTracker.reserve(retry) }
    public func acceptsRetry(_ retry:FieldRetry) -> Bool { fieldTracker.valid(retry) }
    public func consume(_ observation: ScanObservation, ticket: ScanTicket, nowMs: Double, actualIntervalMs: Double? = nil) -> ScanEvent? {
        consumeFrame(observation,ticket:ticket,nowMs:nowMs,actualIntervalMs:actualIntervalMs,scene:nil)
    }
    /// Camera coordinators use the same core-owned scene reference and lifecycle as the votes.
    public func consume(_ observation: ScanObservation, ticket: ScanTicket, nowMs: Double, actualIntervalMs: Double? = nil, scene: SceneFingerprint) -> ScanEvent? {
        consumeFrame(observation,ticket:ticket,nowMs:nowMs,actualIntervalMs:actualIntervalMs,scene:scene)
    }
    private func consumeFrame(_ input: ScanObservation, ticket: ScanTicket, nowMs: Double, actualIntervalMs: Double?, scene: SceneFingerprint?) -> ScanEvent? {
        guard accepts(ticket), ticket.frame > lastFrame else { return nil }
        let confirmationStarted=ProcessInfo.processInfo.systemUptime
        defer { confirmationMs=(ProcessInfo.processInfo.systemUptime-confirmationStarted)*1000 }
        lastInputKinds=Set(input.candidates.map(\.kind))
        lastLayoutReason=Int(input.layoutMetrics["layoutReasonCode"] ?? 0)
        lastFrame = ticket.frame
        decision="scanning"
        let latency = nowMs-ticket.capturedMs
        guard latency >= 0 else { decision="invalidTimestamp";return nil }
        latencies.append(latency); latencies = Array(latencies.suffix(32))
        if let last = lastCapture, ticket.capturedMs > last { gaps.append(ticket.capturedMs-last); gaps = Array(gaps.suffix(32)) }
        lastCapture = ticket.capturedMs
        let l = max(latency, p95(latencies))
        let g = max(l, p95(gaps), actualIntervalMs ?? settings.intervalMs)
        let required = settings.kinds.map { l + Double(settings.hits($0)-1)*g + 200 }.max() ?? 0
        effectiveWindowMs = min(settings.maxWindowMs, max(settings.windowMs, required))
        processingLimited = latency > settings.maxFrameAgeMs ? "frameTooOld" : (required > settings.maxWindowMs ? "windowInsufficient" : nil)
        cleanup(nowMs: nowMs)
        guard latency <= settings.maxFrameAgeMs else { decision="frameTooOld";return nil }
        let observation=scene.map { input.withSceneChanged($0.differs(from:referenceScene)) } ?? input
        // Also works before the first delivery. Visible risks and motion never advance the anchor.
        if referenceScene == nil, !observation.fields.isEmpty || !observation.candidates.isEmpty { referenceScene=scene }
        // A real empty departure retires field identity even if no result was ever delivered.
        if observation.fields.isEmpty && observation.candidates.isEmpty && observation.sceneChanged {
            if lostStart == nil { lostStart=nowMs };lostFrames+=1
            if lostFrames>=3 && nowMs-(lostStart ?? nowMs)>=settings.lostMs {
                deliveredKey=nil;observedKey=nil;pool.removeAll();pending.removeAll();fieldTracker.reset();activeField=nil
                referenceScene=nil
                lostStart=nil;lostFrames=0
            }
        } else { lostStart=nil;lostFrames=0 }
        observeRisks(observation,ticket:ticket,nowMs:nowMs)
        var inputs=observation.candidates
        if !observation.fields.isEmpty {
            guard let chosen=activeField else { processingLimited="multipleTargets";decision="multipleTargets";return nil }
            guard fieldTracker.canConfirm(chosen.1,field:chosen.0) else { processingLimited="fieldIncomplete";decision="fieldIncomplete";return nil }
            let eligible=chosen.0.candidates.filter { settings.kinds.contains($0.kind) && $0.confidence.isFinite && $0.confidence>=settings.minimumConfidence }
            if !eligible.isEmpty { fieldTracker.confirmClean(chosen.1,field:chosen.0,frame:ticket.frame,now:nowMs,required:eligible.map { settings.hits($0.kind) }.max() ?? settings.minimumConfirmations,window:effectiveWindowMs) }
            inputs=chosen.0.candidates + observation.candidates.filter { $0.kind == .barcode || $0.kind == .qrcode }
        }
        var unique: [String: ScanCandidate] = [:]
        for candidate in inputs where settings.kinds.contains(candidate.kind) && candidate.confidence.isFinite && candidate.confidence >= settings.minimumConfidence {
            if unique[candidate.key] == nil || candidate.confidence > unique[candidate.key]!.confidence { unique[candidate.key] = candidate }
        }
        // Base phone and its complete extension belong to one target.
        let virtualBases = Set(unique.values.filter { $0.kind == .virtual }.map { String($0.value.prefix(11)) })
        unique = unique.filter { !($0.value.kind == .phone && virtualBases.contains($0.value.value)) }
        let codes = unique.values.filter { $0.kind == .barcode || $0.kind == .qrcode }
        let numbers = unique.values.filter { $0.kind != .barcode && $0.kind != .qrcode }
        guard numbers.count <= 1, codes.count <= 1 else { pending.removeAll();processingLimited = "multipleTargets";decision="multipleTargets";return nil }
        let candidates = settings.secretSheet ? Array(numbers)+Array(codes) : Array(unique.values)
        if settings.secretSheet && (numbers.isEmpty || codes.isEmpty) { pool.removeAll(); return nil }
        if candidates.isEmpty { decision="noCandidate";return nil }
        let target = Self.key(candidates)
        if observedKey != target {
            // Revoke a delayed callback on conflict, while retaining independent votes.
            pending=pending.filter { Self.key($0.value.candidates)==target };observedKey=target
        }
        // Hints block and erase base-phone votes; clearing frame itself does not vote.
        for base in observation.fields.isEmpty ? observation.extensionBases : [] { hintFrames[base] = 0; hintSeen[base] = nowMs; pool.removeValue(forKey: "phone:"+base) }
        if observation.fields.isEmpty, settings.kinds.contains(.virtual), let phone = numbers.first(where: { $0.kind == .phone }), let clear = hintFrames[phone.value] {
            if !observation.extensionBases.contains(phone.value) { hintFrames[phone.value] = clear+1; if clear+1 >= 3 { hintFrames.removeValue(forKey: phone.value) } }
            return nil
        }
        guard deliveredKey != target else { decision="duplicateTarget";return nil }
        guard !pending.values.contains(where: { Self.key($0.candidates) == target }) else { decision="pending";return nil }
        guard pending.count < settings.eventCapacity else { processingLimited = "backpressure";decision="backpressure";return nil }
        var count = Int.max
        var allDirect = true
        var ready = true
        for c in candidates {
            let n = settings.hits(c.kind)
            let owner=observation.fields.isEmpty ? nil : activeField?.1
            var entry = pool[c.key] ?? Entry(votes: [], seen: nowMs,fieldID:owner,box:c.box)
            let samePlace=entry.box.isEmpty || c.box.isEmpty || (abs(entry.box.midY-c.box.midY)<=max(entry.box.height,c.box.height)*0.8 && abs(entry.box.minX-c.box.minX)<=max(entry.box.width,c.box.width)*0.6)
            if entry.fieldID != owner || !samePlace { entry=Entry(votes:[],seen:nowMs,fieldID:owner,box:c.box) }
            entry.votes = Array(entry.votes.filter { nowMs-$0.time <= settings.maxWindowMs }.suffix(n-1))
            entry.votes.append(Vote(frame: ticket.frame, time: ticket.capturedMs)); entry.seen = nowMs; entry.box=c.box
            if pool[c.key] == nil && pool.count >= settings.capacity, let oldest = pool.min(by: { $0.value.seen < $1.value.seen })?.key { pool.removeValue(forKey: oldest) }
            pool[c.key] = entry
            let window = min(settings.maxWindowMs, max(settings.windowMs, l + Double(n-1)*g + 200))
            let votes = entry.votes.filter { nowMs-$0.time <= window }.count
            let direct = c.direct && c.kind != .privacy && c.confidence > settings.highConfidence && !settings.secretSheet && !fieldTracker.recovering(owner)
            ready = ready && (direct || votes >= n)
            count = min(count, votes); allDirect = allDirect && direct
        }
        if !observation.fields.isEmpty,let field=activeField,!fieldTracker.allows(field.1,revision:field.2) { processingLimited="fieldIncomplete";decision="recovering";return nil }
        guard ready else { decision="waitingForConfirmations";return nil }
        decision="pending"
        var event = ScanEvent(id: UUID(), ticket: ticket, candidates: candidates, hits: count, method: allDirect ? "confidence" : "votes")
        event.sourceScene=scene
        if !observation.fields.isEmpty, let field=activeField { event.fieldID=field.1;event.fieldRevision=field.2 }
        pending[event.id] = event
        return event
    }
}

public enum PreviewGeometry {
    public static func imageRect(region: CGRect, preview: CGSize, image: CGSize) -> CGRect {
        guard preview.width > 0, preview.height > 0, image.width > 0, image.height > 0 else { return .zero }
        let scale = max(preview.width/image.width, preview.height/image.height)
        let dx = (image.width*scale-preview.width)/2, dy = (image.height*scale-preview.height)/2
        return CGRect(x:(region.minX+dx)/scale,y:(region.minY+dy)/scale,width:region.width/scale,height:region.height/scale).intersection(CGRect(origin:.zero,size:image))
    }
}
