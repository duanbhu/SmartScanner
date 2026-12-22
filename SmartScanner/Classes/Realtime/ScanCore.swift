import Foundation
import CoreGraphics

public enum ScanKind: String, Codable, CaseIterable { case phone, privacy, virtual, barcode, qrcode }
extension ScanKind {
    var isCode: Bool { self == .barcode || self == .qrcode }
}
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
    var phoneOrVirtual: Bool { kinds == [.phone, .virtual] }
    public var lineBreaks = false
    public var phoneLineBreaks: Bool?
    public var extensionLineBreaks: Bool?
    public var requiresOrderNumber = false
    public var orderNumberPattern: String?
    public var barcodeFormats: Set<String> = []
    public var parallelRecognition = false
    var pairsOrderAndNumber: Bool { requiresOrderNumber && kinds.contains { !$0.isCode } }
    public init() {}
    public func hits(_ kind: ScanKind) -> Int { confirmations[kind] ?? (kind.isCode ? 1 : minimumConfirmations) }
    public func validate() throws {
        guard !kinds.isEmpty, (0...1).contains(highConfidence), (0...highConfidence).contains(minimumConfidence),
              minimumConfirmations >= 2, confirmations.allSatisfy({ $0.value >= ($0.key.isCode ? 1 : 2) }),
              [intervalMs, windowMs, maxWindowMs, maxFrameAgeMs, lostMs].allSatisfy({ $0.isFinite }),
              intervalMs > 0, windowMs > 0, maxWindowMs >= windowMs, maxFrameAgeMs > 0,
              lostMs >= 0, capacity > 0, eventCapacity > 0,
              kinds.allSatisfy({ Double(hits($0)-1) * intervalMs + 200 <= maxWindowMs }),
              !requiresOrderNumber || (kinds.contains(.barcode) && !kinds.contains(.qrcode)),
              !kinds.contains(where: { $0.isCode }) || kinds.allSatisfy({ $0.isCode }) || pairsOrderAndNumber,
              orderNumberPattern == nil || requiresOrderNumber else {
            throw NSError(domain: "SmartScanner.Configuration", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid or unreachable scanner configuration"])
        }
        if let pattern = orderNumberPattern { _ = try NSRegularExpression(pattern: pattern) }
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
    public let barcodeFormat: String?
    public var key: String { kind.rawValue + ":" + value }
    public init(kind: ScanKind, value: String, confidence: Double, direct: Bool, box: CGRect = .zero, barcodeFormat: String? = nil) {
        self.kind = kind; self.value = value; self.confidence = confidence; self.direct = direct; self.box = box; self.barcodeFormat = barcodeFormat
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
    // 仅单号码有效，指实际参与这次确认的第一帧采集时间。
    var firstVoteMs: Double? = nil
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
    private struct Vote {
        let frame: UInt64
        let time: Double
        var clearWrap = false
    }
    private struct Entry { var votes: [Vote]; var seen: Double; let fieldID: UUID?; var box: CGRect }
    private var pool: [String: Entry] = [:]
    private var pending: [UUID: ScanEvent] = [:]
    private var orderNumber: String?
    private var orderSeen = -Double.infinity
    // Only a validated, simultaneous pair can anchor OCR-only votes. A missed
    // barcode never refreshes the deadline or produces an event on its own.
    private struct PairAnchor {
        let number: ScanCandidate
        let captured: Double
        let scene: SceneFingerprint?
        var supplemented = false
        func matches(_ candidate: ScanCandidate) -> Bool {
            let a = number.box, b = candidate.box
            return number.key == candidate.key && !b.isEmpty &&
                abs(a.midY-b.midY) <= max(a.height,b.height)*0.8 &&
                abs(a.midX-b.midX) <= max(a.width,b.width)*0.35
        }
    }
    private var pairAnchor: PairAnchor?

    private func voteWithoutBarcode(_ o: ScanObservation, ticket: ScanTicket, now: Double) {
        guard let anchor = pairAnchor, pending.isEmpty, orderNumber != nil,
              !o.candidates.contains(where: { $0.kind.isCode }) else { return }
        let eligible = o.candidates.filter { settings.kinds.contains($0.kind) }
        guard !eligible.isEmpty else { return }
        guard eligible.count == 1, let number = eligible.first, anchor.matches(number) else {
            clearOrder()
            return
        }
        guard number.confidence.isFinite, number.confidence >= settings.minimumConfidence,
              var entry = pool[number.key], !entry.votes.isEmpty else { return }
        if !o.fields.isEmpty {
            guard o.fields.count == 1, let field = o.fields.first, field.risks.isEmpty,
                  field.candidates.count == 1, field.candidates.first?.key == number.key else { return }
            trackFields(o, nowMs: now)
            guard let active = activeField, active.1 == entry.fieldID,
                  fieldTracker.canConfirm(active.1, field: field),
                  fieldTracker.allows(active.1, revision: active.2), pool[number.key] != nil else { return }
        } else if entry.fieldID != nil { return }
        entry.votes = Array(entry.votes.suffix(settings.hits(number.kind)-1))
        entry.votes.append(Vote(frame: ticket.frame, time: ticket.capturedMs))
        entry.seen = now
        pool[number.key] = entry
        pairAnchor?.supplemented = true
        decision = "numberVoteWithoutBarcode"
    }

    // Code votes belong to the payload, never to a particular OCR field or print position.
    private var codeVotes: [Data: [Vote]] = [:]
    private var previewContact: PairAnchor?
    private var pairingReason = ""
    private var matchingOrders = 0
    private var lastVoteScene: SceneFingerprint?

    private func rejection(_ c: ScanCandidate) -> String? {
        guard settings.kinds.contains(c.kind) else { return "disabledKind" }
        if c.value.isEmpty { return "empty" }
        if c.kind.isCode {
            if !settings.barcodeFormats.isEmpty && !settings.barcodeFormats.contains(c.barcodeFormat ?? "") { return "format" }
            if let pattern = orderPattern {
                let range = NSRange(c.value.startIndex..., in: c.value)
                if pattern.firstMatch(in: c.value, range: range)?.range != range { return "pattern" }
            }
        }
        return c.confidence.isFinite && c.confidence >= settings.minimumConfidence ? nil : "confidence"
    }

    private func voteCodes(_ codes: [ScanCandidate], ticket: ScanTicket, now: Double) {
        let required = settings.hits(.barcode)
        var seen = Set<Data>()
        for code in codes {
            let key = Data(code.value.utf8)
            guard seen.insert(key).inserted else { continue }
            if codeVotes[key] == nil, codeVotes.count >= settings.capacity,
               let oldest = codeVotes.min(by: { ($0.value.last?.time ?? 0) < ($1.value.last?.time ?? 0) })?.key {
                codeVotes.removeValue(forKey: oldest)
            }
            var votes = Array((codeVotes[key] ?? []).filter { now - $0.time <= effectiveWindowMs }.suffix(required - 1))
            votes.append(Vote(frame: ticket.frame, time: ticket.capturedMs))
            codeVotes[key] = votes
        }
    }

    // Before the first pair only consecutive, clean observations at the same location count.
    private func previewVote(_ o: ScanObservation, ticket: ScanTicket, now: Double, scene: SceneFingerprint?) {
        guard (orderNumber != nil || codeVotes.isEmpty), pending.isEmpty, o.extensionBases.isEmpty,
              !o.candidates.contains(where: { $0.kind.isCode }) else { return }
        let numbers = o.candidates.filter { rejection($0) == nil }
        guard numbers.count == 1, let number = numbers.first, !number.box.isEmpty else { return }
        var owner: UUID?
        if !o.fields.isEmpty {
            guard o.fields.count == 1, let field = o.fields.first, field.risks.isEmpty,
                  field.candidates.count == 1, field.candidates.first?.key == number.key else { return }
            trackFields(o, nowMs: now)
            guard let active = activeField, fieldTracker.canConfirm(active.1, field: field),
                  fieldTracker.allows(active.1, revision: active.2) else { return }
            owner = active.1
        }
        var votes = pool[number.key].flatMap { $0.fieldID == owner ? $0.votes : nil } ?? []
        votes = Array(votes.suffix(settings.hits(number.kind)-1))
        votes.append(Vote(frame: ticket.frame, time: ticket.capturedMs))
        pool[number.key] = Entry(votes: votes, seen: now, fieldID: owner, box: number.box)
        previewContact = PairAnchor(number: number, captured: ticket.capturedMs, scene: scene)
        pairingReason = "contactFirst"
    }

    private var orderPattern: NSRegularExpression?
    private var deliveredKey: String?
    private var observedKey: String?
    private var numberConflictUntil = -Double.infinity
    private var wrapConflictUntil = -Double.infinity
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
        case "waitingForOrderNumber": reason=12
        case "numberVoteWithoutBarcode": reason=13
        case "waitingForContactNumber": reason=14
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
    // Explicit opt-in only. Never merge decoded values into performanceMetrics.
    func pairDiagnostics(_ input: ScanObservation) -> [String: Any] {
        let o = NumberParser.recoveringPrivacy(input, kinds: settings.kinds)
        let contacts = o.candidates.filter { !$0.kind.isCode && rejection($0) == nil }
        let rows = o.candidates.map { c -> [String: Any] in
            let votes = c.kind.isCode ? codeVotes[Data(c.value.utf8)] : pool[c.key]?.votes
            let bounds = [c.box.minX, c.box.minY, c.box.width, c.box.height]
            var row: [String: Any] = ["kind": c.kind.rawValue, "value": c.value, "format": c.barcodeFormat ?? "",
                "box": bounds.allSatisfy(\.isFinite) ? bounds : [], "confidence": c.confidence.isFinite ? c.confidence : -1,
                "filter": rejection(c) ?? "eligible", "votes": votes?.count ?? 0, "required": settings.hits(c.kind),
                "voted": votes?.last?.frame == lastFrame, "direct": c.direct]
            if c.kind.isCode {
                row["matches"] = contacts.filter { Self.plausiblePair(code: c.box, number: $0.box) }.map(\.value)
            }
            return row
        }
        return ["candidates": rows, "pairing": pairingReason.isEmpty ? decision : pairingReason,
                "matchingOrders": matchingOrders, "decision": decision, "order": orderNumber ?? "",
                "generation": generation, "pending": pending.count, "windowMs": effectiveWindowMs]
    }

    var diagnosticState: [String:Any] {
        ["status":processingLimited ?? "scanning", "decision":decision, "deliveredKey":deliveredKey ?? "", "observedKey":observedKey ?? "", "activeField":activeField?.1.uuidString ?? "", "votes":pool.mapValues { $0.votes.count }, "pending":pending.count, "fields":fieldTracker.diagnosticRecords]
    }
    public init(settings: ScanSettings) throws { try settings.validate(); self.settings = settings; orderPattern = try settings.orderNumberPattern.map { try NSRegularExpression(pattern: "\\A(?:\($0))\\z") } }
    public func ticket(capturedMs: Double) -> ScanTicket {
        nextFrame &+= 1
        return ScanTicket(session: session, generation: generation, frame: nextFrame, capturedMs: capturedMs)
    }
    public func accepts(_ ticket: ScanTicket) -> Bool { ticket.session == session && ticket.generation == generation && !completed }
    public func invalidate(resetDelivered: Bool = false, newSession: Bool = false) {
        numberConflictUntil = -Double.infinity
        wrapConflictUntil = -Double.infinity
        generation &+= 1; orderNumber = nil; pool.removeAll(); pending.removeAll(); hintFrames.removeAll(); hintSeen.removeAll()
        pairAnchor = nil; previewContact = nil; codeVotes.removeAll(); lastVoteScene = nil
        latencies.removeAll(); gaps.removeAll(); lastCapture = nil; lastFrame = 0; observedKey = nil
        lostStart = nil; lostFrames = 0; processingLimited = nil; decision="scanning"
        if resetDelivered { deliveredKey = nil; completed = false; referenceScene = nil }
        if newSession { session = UUID(); fieldTracker.reset(); activeField = nil; referenceScene = nil }
    }
    public func reset(settings: ScanSettings) throws {
        try settings.validate(); self.settings = settings; orderPattern = try settings.orderNumberPattern.map { try NSRegularExpression(pattern: "\\A(?:\($0))\\z") }; invalidate(resetDelivered: true); fieldTracker.reset(); activeField = nil
    }
    private func clearOrder() {
        pairAnchor = nil; previewContact = nil; codeVotes.removeAll(); lastVoteScene = nil
        orderNumber = nil
        pool.removeAll()
        pending.removeAll()
        fieldTracker.reset()
        activeField = nil
        hintFrames.removeAll()
        hintSeen.removeAll()
    }
    public func cleanup(nowMs: Double) {
        if !codeVotes.isEmpty { codeVotes = codeVotes.filter { nowMs - ($0.value.last?.time ?? 0) <= settings.maxWindowMs } }
        if orderNumber != nil && nowMs-orderSeen > settings.maxWindowMs { clearOrder() }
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
        codeVotes.removeAll()
        for c in event.candidates { pool.removeValue(forKey:c.key) }
        if let id=event.fieldID { fieldTracker.didDeliver(id) }
        decision="delivered"
        lostStart = nil; lostFrames = 0
        if settings.mode == .singleShot { completed = true; pending.removeAll() }
        return event
    }
    private static func key(_ candidates: [ScanCandidate]) -> String { candidates.map(\.key).sorted().map { "\($0.utf8.count):\($0)" }.joined() }
    private func p95(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }; return values.sorted()[min(values.count-1, Int(ceil(Double(values.count)*0.95))-1)]
    }
    /// Risks may arrive before a local re-recognition. This stage never casts a vote.
    public func observeRisks(_ o:ScanObservation, ticket:ScanTicket, nowMs:Double) {
        guard accepts(ticket),nowMs>=ticket.capturedMs,nowMs-ticket.capturedMs<=settings.maxFrameAgeMs,!o.fields.isEmpty else { return }
        trackFields(NumberParser.recoveringPrivacy(o, kinds: settings.kinds), nowMs: nowMs)
    }
    private func trackFields(_ o: ScanObservation, nowMs: Double) {
        guard !o.fields.isEmpty else { return }
        let pinned=Set(pending.values.compactMap(\.fieldID))
        let voting=Set(pool.values.filter { $0.votes.contains { nowMs-$0.time<=settings.maxWindowMs } }.compactMap(\.fieldID))
        let selection=fieldTracker.observe(o,kinds:settings.kinds,now:nowMs,protected:pinned,voting:voting,phoneOrVirtual:settings.phoneOrVirtual)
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
    /// Use a fresh tracker per image. A still has no independent frames to vote on.
    public static func recognizeStill(_ observation: ScanObservation, settings: ScanSettings) throws -> ScanEvent? {
        let core = try ScanCore(settings: settings)
        return core.consumeFrame(observation, ticket: core.ticket(capturedMs: 0), nowMs: 0,
                                 actualIntervalMs: nil, scene: nil, still: true)
    }

    // Both boxes use OCR crop coordinates. A barcode above the crop can have negative y.
    private static func plausiblePair(code: CGRect, number: CGRect) -> Bool {
        guard !code.isEmpty, !number.isEmpty,
              [code.minX, code.maxX, code.minY, code.maxY, number.minX, number.maxX,
               number.minY, number.maxY].allSatisfy(\.isFinite) else { return false }
        let overlap = min(code.maxX, number.maxX) - max(code.minX, number.minX)
        let gap = max(code.minY - number.maxY, number.minY - code.maxY)
        // Scale the distance limit with the printed fields, independent of camera resolution.
        return overlap >= min(code.width, number.width) * 0.25 && gap <= max(code.width, number.width) * 2
    }

    private func consumeFrame(_ input: ScanObservation, ticket: ScanTicket, nowMs: Double, actualIntervalMs: Double?, scene: SceneFingerprint?, still: Bool = false) -> ScanEvent? {
        guard accepts(ticket), ticket.frame > lastFrame else { return nil }
        let confirmationStarted=ProcessInfo.processInfo.systemUptime
        defer { confirmationMs=(ProcessInfo.processInfo.systemUptime-confirmationStarted)*1000 }
        lastInputKinds=Set(input.candidates.map(\.kind))
        lastLayoutReason=Int(input.layoutMetrics["layoutReasonCode"] ?? 0)
        lastFrame = ticket.frame
        decision="scanning"; pairingReason = ""; matchingOrders = 0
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
        let parsed = still ? input : NumberParser.recoveringPrivacy(input, kinds: settings.kinds)
        let observation=scene.map { parsed.withSceneChanged($0.differs(from:referenceScene)) } ?? parsed
        if parsed.candidates.count != input.candidates.count {
            lastInputKinds.insert(.privacy)
            lastLayoutReason = 0
        }
        // Also works before the first delivery. Visible risks and motion never advance the anchor.
        if referenceScene == nil, !observation.fields.isEmpty || !observation.candidates.isEmpty { referenceScene=scene }
        // A real empty departure retires field identity even if no result was ever delivered.
        if observation.fields.isEmpty && observation.candidates.isEmpty && observation.sceneChanged {
            if lostStart == nil { lostStart=nowMs };lostFrames+=1
            if lostFrames>=3 && nowMs-(lostStart ?? nowMs)>=settings.lostMs {
                numberConflictUntil = -Double.infinity
                wrapConflictUntil = -Double.infinity
                deliveredKey=nil;observedKey=nil;orderNumber=nil;pairAnchor=nil;pool.removeAll();pending.removeAll();fieldTracker.reset();activeField=nil
                codeVotes.removeAll(); previewContact = nil; lastVoteScene = nil
                referenceScene=nil
                lostStart=nil;lostFrames=0
            }
        } else { lostStart=nil;lostFrames=0 }
        let mixed = settings.pairsOrderAndNumber
        let codeCandidates = observation.candidates.filter { c in
            guard c.kind.isCode else { return false }
            let reason = rejection(c)
            return reason == nil || reason == "confidence"
        }
        var eligibleCodes = codeCandidates.filter { $0.confidence.isFinite && $0.confidence >= settings.minimumConfidence }
        if mixed {
            if input.sceneChanged || scene?.differs(from: lastVoteScene) == true {
                clearOrder()
                pairingReason = "sceneChanged"
            }
            let contacts = observation.candidates.filter { !$0.kind.isCode && rejection($0) == nil }
            if let preview = previewContact {
                let age = ticket.capturedMs - preview.captured
                if age < 0 || age > min(1200, effectiveWindowMs) || contacts.count != 1 ||
                    !preview.matches(contacts[0]) || !observation.extensionBases.isEmpty ||
                    observation.fields.contains(where: { !$0.risks.isEmpty }) {
                    clearOrder()
                }
            }
            if let anchor = pairAnchor {
                let age = ticket.capturedMs - anchor.captured
                if age < 0 || age > min(1200, effectiveWindowMs) {
                    if anchor.supplemented { clearOrder() } else { pairAnchor = nil }
                }
            }
            if !eligibleCodes.isEmpty && !contacts.isEmpty {
                let matches = eligibleCodes.filter { code in contacts.contains { Self.plausiblePair(code: code.box, number: $0.box) } }
                matchingOrders = Set(matches.map { Data($0.value.utf8) }).count
                let distinct = Set(eligibleCodes.map { Data($0.value.utf8) }).count
                let unknown = eligibleCodes.contains { $0.box.isEmpty || ![$0.box.minX,$0.box.maxX,$0.box.minY,$0.box.maxY].allSatisfy(\.isFinite) }
                if matchingOrders != 1 || (distinct > 1 && unknown) {
                    pairingReason = unknown ? "unknownPosition" : (matchingOrders == 0 ? "noSpatialMatch" : "ambiguousOrders")
                    clearOrder()
                    processingLimited = "multipleTargets"; decision = "multipleTargets"
                    return nil
                }
                if distinct > 1 { pairingReason = "uniqueSpatialMatch" }
                eligibleCodes = matches
            }
            if !still && (pairAnchor == nil || !eligibleCodes.isEmpty) { lastVoteScene = scene }
        }
        let targets = settings.requiresOrderNumber && !mixed ? codeCandidates : eligibleCodes
        if let first = targets.first, targets.dropFirst().contains(where: { !$0.value.utf8.elementsEqual(first.value.utf8) }) {
            // Multiple codes without a contact can only establish code votes.
            if mixed {
                if orderNumber != nil || !pool.isEmpty || !pending.isEmpty {
                    clearOrder()
                }
                if !still { voteCodes(eligibleCodes, ticket: ticket, now: nowMs); lastVoteScene = scene }
                pairingReason = "noContactToDisambiguate"
            } else if settings.requiresOrderNumber { clearOrder() } else { pending.removeAll() }
            processingLimited = "multipleTargets"; decision = "multipleTargets"
            return nil
        }
        if settings.requiresOrderNumber {
            guard let code = eligibleCodes.first else {
                processingLimited = "waitingForOrderNumber"
                decision = "waitingForOrderNumber"
                if mixed && !still && codeCandidates.isEmpty {
                    if pairAnchor != nil { voteWithoutBarcode(observation, ticket: ticket, now: nowMs) }
                    else { previewVote(observation, ticket: ticket, now: nowMs, scene: scene) }
                }
                return nil
            }
            if let old = orderNumber, !code.value.utf8.elementsEqual(old.utf8) {
                clearOrder()
                pairingReason = "orderChanged"
            }
            if mixed && !still {
                voteCodes(eligibleCodes, ticket: ticket, now: nowMs)
                lastVoteScene = scene
            }
            orderNumber = code.value
            orderSeen = ticket.capturedMs
            previewContact = nil
        }
        if still {
            // An album image has no user-selected viewfinder to disambiguate two contacts.
            let completeFields = observation.fields.filter { field in
                field.risks.isEmpty && field.candidates.contains { settings.kinds.contains($0.kind) }
            }
            guard completeFields.count <= 1 else { return nil }
        }
        trackFields(observation, nowMs: nowMs)
        var inputs = observation.candidates
        if !observation.fields.isEmpty {
            guard let chosen=activeField else { processingLimited="multipleTargets";decision="multipleTargets";return nil }
            guard fieldTracker.canConfirm(chosen.1,field:chosen.0) else { processingLimited="fieldIncomplete";decision="fieldIncomplete";return nil }
            let eligible=chosen.0.candidates.filter { settings.kinds.contains($0.kind) && $0.confidence.isFinite && $0.confidence>=settings.minimumConfidence }
            if !eligible.isEmpty { fieldTracker.confirmClean(chosen.1,field:chosen.0,frame:ticket.frame,now:nowMs,required:eligible.map { settings.hits($0.kind) }.max() ?? settings.minimumConfirmations,window:effectiveWindowMs) }
            inputs=chosen.0.candidates
        }
        var unique: [String: ScanCandidate] = [:]
        for candidate in inputs where !candidate.kind.isCode && settings.kinds.contains(candidate.kind) && candidate.confidence.isFinite && candidate.confidence >= settings.minimumConfidence {
            if unique[candidate.key] == nil || candidate.confidence > unique[candidate.key]!.confidence { unique[candidate.key] = candidate }
        }
        // Base phone and its complete extension belong to one target.
        let virtualBases = Set(unique.values.filter { $0.kind == .virtual }.map { String($0.value.prefix(11)) })
        unique = unique.filter { !($0.value.kind == .phone && virtualBases.contains($0.value.value)) }
        let numbers = unique.values
        guard numbers.count <= 1 else { pending.removeAll();processingLimited = "multipleTargets";decision="multipleTargets";return nil }
        var candidates = Array(numbers)
        if settings.pairsOrderAndNumber {
            guard let number = numbers.first else {
                processingLimited = "waitingForContactNumber"
                decision = "waitingForContactNumber"
                return nil
            }
            guard let code = eligibleCodes.filter({ Self.plausiblePair(code: $0.box, number: number.box) })
                .max(by: { $0.confidence < $1.confidence }) else {
                clearOrder()
                processingLimited = "multipleTargets"
                decision = "multipleTargets"
                return nil
            }
            if pairingReason.isEmpty { pairingReason = "paired" }
            candidates.append(code)
        } else if let code = eligibleCodes.max(by: {
            if $0.confidence != $1.confidence { return $0.confidence < $1.confidence }
            return $0.kind == .qrcode && $1.kind == .barcode
        }) {
            candidates.append(code)
        }
        if settings.pairsOrderAndNumber, !still, let number = numbers.first {
            if let previous = pairAnchor, !previous.matches(number) {
                pool.removeValue(forKey: previous.number.key)
                pending.removeAll()
            }
            pairAnchor = PairAnchor(number: number, captured: ticket.capturedMs, scene: scene)
        }
        if candidates.isEmpty { decision="noCandidate";return nil }
        let target = Self.key(candidates)
        // 模糊帧或补读后出现冲突，重新计票。清晰且独立的号码仍保留各自的票。
        if settings.phoneOrVirtual, observation.layoutMetrics["numberNeedsConfirmation"] == 1 {
            numberConflictUntil = nowMs + effectiveWindowMs
        }
        if settings.phoneOrVirtual, let number = numbers.first, observedKey != target {
            let conflict = pool.contains { key, entry in
                key != number.key && nowMs - entry.seen <= effectiveWindowMs &&
                (entry.box.isEmpty || number.box.isEmpty || entry.box.intersects(number.box))
            }
            if conflict && nowMs <= numberConflictUntil {
                wrapConflictUntil = nowMs + effectiveWindowMs
                pool = pool.filter { !$0.value.box.intersects(number.box) }
                numberConflictUntil = nowMs + effectiveWindowMs
            }
        }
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
        if still {
            return ScanEvent(id: UUID(), ticket: ticket, candidates: candidates, hits: 1, method: "singleImage")
        }
        guard deliveredKey != target else { decision="duplicateTarget";return nil }
        guard !pending.values.contains(where: { Self.key($0.candidates) == target }) else { decision="pending";return nil }
        guard pending.count < settings.eventCapacity else { processingLimited = "backpressure";decision="backpressure";return nil }
        var count = Int.max
        var firstVoteMs: Double?
        var allDirect = true
        var ready = true
        for c in candidates {
            let n = settings.hits(c.kind)
            if mixed && c.kind.isCode {
                let votes = codeVotes[Data(c.value.utf8)]?.count ?? 0
                ready = ready && votes >= n
                count = min(count, votes)
                allDirect = false
                continue
            }
            let owner=observation.fields.isEmpty ? nil : activeField?.1
            var entry = pool[c.key] ?? Entry(votes: [], seen: nowMs,fieldID:owner,box:c.box)
            let samePlace=entry.box.isEmpty || c.box.isEmpty || (abs(entry.box.midY-c.box.midY)<=max(entry.box.height,c.box.height)*0.8 && abs(entry.box.minX-c.box.minX)<=max(entry.box.width,c.box.width)*0.6)
            if entry.fieldID != owner || !samePlace { entry=Entry(votes:[],seen:nowMs,fieldID:owner,box:c.box) }
            entry.votes = Array(entry.votes.filter { nowMs-$0.time <= settings.maxWindowMs }.suffix(n-1))
            // 仅默认策略下连续两次清晰跨行读数可以加速，冲突后仍需完整确认。
            let clearWrap = settings.phoneOrVirtual && n == 3 && candidates.count == 1 &&
                observation.layoutMetrics["clearWrap"] == 1 && nowMs > wrapConflictUntil &&
                c.confidence >= settings.highConfidence && !fieldTracker.recovering(owner)
            let previous = entry.votes.last
            entry.votes.append(Vote(frame: ticket.frame, time: ticket.capturedMs, clearWrap: clearWrap))
            entry.seen = nowMs
            entry.box = c.box
            if pool[c.key] == nil && pool.count >= settings.capacity, let oldest = pool.min(by: { $0.value.seen < $1.value.seen })?.key { pool.removeValue(forKey: oldest) }
            pool[c.key] = entry
            let window = min(settings.maxWindowMs, max(settings.windowMs, l + Double(n-1)*g + 200))
            let votes = entry.votes.filter { nowMs-$0.time <= window }.count
            let verifyNumber = settings.phoneOrVirtual && (nowMs <= numberConflictUntil ||
                observation.fields.filter { !$0.privacyOnly && !$0.candidates.isEmpty }.count > 1)
            let direct = !verifyNumber && c.direct && c.kind != .privacy && c.confidence > settings.highConfidence && !fieldTracker.recovering(owner)
            let fastWrap = clearWrap && previous?.clearWrap == true &&
                previous?.frame == ticket.frame &- 1 && votes >= 2
            if settings.phoneOrVirtual && candidates.count == 1 && (direct || fastWrap || votes >= n) {
                firstVoteMs = direct ? ticket.capturedMs : entry.votes.suffix(fastWrap ? 2 : n).first?.time
            }
            ready = ready && (direct || fastWrap || votes >= n)
            count = min(count, votes); allDirect = allDirect && direct
        }
        if !observation.fields.isEmpty,let field=activeField,!fieldTracker.allows(field.1,revision:field.2) { processingLimited="fieldIncomplete";decision="recovering";return nil }
        guard ready else { decision="waitingForConfirmations";return nil }
        decision="pending"
        var event = ScanEvent(id: UUID(), ticket: ticket, candidates: candidates, hits: count, method: allDirect ? "confidence" : "votes")
        event.firstVoteMs = firstVoteMs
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
