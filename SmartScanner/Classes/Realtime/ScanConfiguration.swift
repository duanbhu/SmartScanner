import Foundation

@objc(SmartScannerScanMode) public enum ScannerMode: Int { case continuous, singleShot }

@objc(SmartScannerScanScenario)
public enum ScanScenario: Int {
    case orderNumber, orderAndContact, orderAndContactWithOptionalVirtual
    case contact, phoneOrVirtual, code

    var options: DetecteOptions {
        switch self {
        case .orderNumber: return .barcode
        case .orderAndContact, .orderAndContactWithOptionalVirtual: return [.barcode, .phoneNumber, .privacyNumber]
        case .contact: return [.phoneNumber, .privacyNumber]
        case .phoneOrVirtual: return [.phoneNumber, .virtualNumber]
        case .code: return .allcode
        }
    }
}

@objc(SmartScannerScanConfiguration)
@objcMembers public final class ScanConfiguration: NSObject, NSCopying {
    public var scenario: ScanScenario = .code
    public var ocrEngine: OcrEngine = .disabled
    public var barcodeEngine: BarcodeEngine = .disabled
    public var allowVirtualNumber = false
    @nonobjc public var allowedOptions: DetecteOptions?
    public var orderNumberPattern: String?
    public var barcodeFormats: [String] = []
    /// Pair selection waits when more than one eligible barcode is visible.
    public var parallelRecognition = false
    public var mode: ScannerMode = .continuous
    public var highConfidenceThreshold = 0.95
    public var minimumCandidateConfidence = 0.50
    public var minimumConfirmations: NSNumber?
    public var phoneConfirmations: NSNumber?
    public var privacyConfirmations: NSNumber?
    public var virtualConfirmations: NSNumber?
    // 快速扫过运单或号码时缩短采样间隔，切换场景时只保留调用方显式设置的值。
    private var intervalOverrideMs: Double?
    public var recognitionIntervalMs: Double {
        get { intervalOverrideMs ?? (scenario == .orderNumber || scenario == .phoneOrVirtual ? 80 : 200) }
        set { intervalOverrideMs = newValue }
    }
    public var candidateWindowMs = 2000.0
    public var maxCandidateWindowMs = 6000.0
    public var maxFrameAgeMs = 2000.0
    public var targetLostResetMs = 800.0
    public var candidateCapacity = 32
    public var eventCapacity = 16
    public var supportsLineBreaks = false
    public var phoneLineBreaks: NSNumber?
    public var extensionLineBreaks: NSNumber?
    public var includeROISnapshot = false
    public func copy(with zone: NSZone? = nil) -> Any {
        let c = ScanConfiguration()
        c.scenario = scenario; c.ocrEngine = ocrEngine; c.barcodeEngine = barcodeEngine
        c.allowVirtualNumber = allowVirtualNumber; c.allowedOptions = allowedOptions; c.orderNumberPattern = orderNumberPattern; c.barcodeFormats = barcodeFormats; c.parallelRecognition = parallelRecognition
        c.phoneLineBreaks=phoneLineBreaks; c.extensionLineBreaks=extensionLineBreaks
        c.mode = mode; c.highConfidenceThreshold = highConfidenceThreshold; c.minimumCandidateConfidence = minimumCandidateConfidence
        c.minimumConfirmations = minimumConfirmations; c.phoneConfirmations = phoneConfirmations; c.privacyConfirmations = privacyConfirmations; c.virtualConfirmations = virtualConfirmations
        c.intervalOverrideMs = intervalOverrideMs; c.candidateWindowMs = candidateWindowMs; c.maxCandidateWindowMs = maxCandidateWindowMs; c.maxFrameAgeMs = maxFrameAgeMs
        c.targetLostResetMs = targetLostResetMs; c.candidateCapacity = candidateCapacity; c.eventCapacity = eventCapacity; c.supportsLineBreaks = supportsLineBreaks; c.includeROISnapshot = includeROISnapshot
        return c
    }
    var options: DetecteOptions {
        let defaults = scenario == .orderAndContactWithOptionalVirtual && allowVirtualNumber
            ? scenario.options.union(.virtualNumber) : scenario.options
        return allowedOptions.map { defaults.intersection($0) } ?? defaults
    }

    func snapshot(providesTextConfidence: Bool) throws -> ScanSettings {
        let options = self.options
        let mustPair = scenario == .orderAndContact || scenario == .orderAndContactWithOptionalVirtual
        guard !mustPair || (options.contains(.barcode) && options.containsText) else {
            throw NSError(domain: "SmartScanner.Configuration", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "A combined scan needs both barcode and contact number kinds"])
        }
        guard options.containsText == (ocrEngine != .disabled),
              (!options.intersection(.allcode).isEmpty) == (barcodeEngine != .disabled) else {
            throw NSError(domain: "SmartScanner.Configuration", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Select an engine for each enabled recognition task"])
        }
        var s = ScanSettings(); s.kinds = []
        for (option, kind) in [(DetecteOptions.phoneNumber, ScanKind.phone), (.privacyNumber,.privacy), (.virtualNumber,.virtual), (.barcode,.barcode), (.qrcode,.qrcode)] where options.contains(option) { s.kinds.insert(kind) }
        s.mode = mode == .continuous ? .continuous : .singleShot
        s.highConfidence = highConfidenceThreshold; s.minimumConfidence = minimumCandidateConfidence
        s.minimumConfirmations = minimumConfirmations?.intValue ?? 3
        s.confirmations[.phone] = phoneConfirmations?.intValue; s.confirmations[.privacy] = privacyConfirmations?.intValue
        s.confirmations[.virtual] = virtualConfirmations?.intValue ?? minimumConfirmations?.intValue ?? 3
        s.intervalMs = recognitionIntervalMs; s.windowMs = candidateWindowMs; s.maxWindowMs = maxCandidateWindowMs; s.maxFrameAgeMs = maxFrameAgeMs
        s.lostMs = targetLostResetMs; s.capacity = candidateCapacity; s.eventCapacity = eventCapacity
        s.phoneLineBreaks=phoneLineBreaks?.boolValue; s.extensionLineBreaks=extensionLineBreaks?.boolValue
        s.lineBreaks = supportsLineBreaks; s.requiresOrderNumber = [.orderNumber, .orderAndContact, .orderAndContactWithOptionalVirtual].contains(scenario)
        // 纯单号默认排除货架短码，避免它们触发多码等待；业务正则可覆盖此规则。
        s.orderNumberPattern = orderNumberPattern ?? (scenario == .orderNumber ? ".{6,}" : nil)
        s.barcodeFormats = Set(barcodeFormats); s.parallelRecognition = parallelRecognition
        try s.validate()
        if options.containsText && !providesTextConfidence {
            s.minimumConfidence = 0
            s.highConfidence = 1
        }
        return s
    }
}
