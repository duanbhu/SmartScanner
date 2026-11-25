import Foundation

@objc(SmartScannerScanMode) public enum ScannerMode: Int { case continuous, singleShot }

@objc(SmartScannerScanConfiguration)
@objcMembers public final class ScanConfiguration: NSObject, NSCopying {
    public var mode: ScannerMode = .continuous
    public var highConfidenceThreshold = 0.95
    public var minimumCandidateConfidence = 0.50
    public var minimumConfirmations: NSNumber?
    public var phoneConfirmations: NSNumber?
    public var privacyConfirmations: NSNumber?
    public var virtualConfirmations: NSNumber?
    public var recognitionIntervalMs = 200.0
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
        c.phoneLineBreaks=phoneLineBreaks; c.extensionLineBreaks=extensionLineBreaks
        c.mode = mode; c.highConfidenceThreshold = highConfidenceThreshold; c.minimumCandidateConfidence = minimumCandidateConfidence
        c.minimumConfirmations = minimumConfirmations; c.phoneConfirmations = phoneConfirmations; c.privacyConfirmations = privacyConfirmations; c.virtualConfirmations = virtualConfirmations
        c.recognitionIntervalMs = recognitionIntervalMs; c.candidateWindowMs = candidateWindowMs; c.maxCandidateWindowMs = maxCandidateWindowMs; c.maxFrameAgeMs = maxFrameAgeMs
        c.targetLostResetMs = targetLostResetMs; c.candidateCapacity = candidateCapacity; c.eventCapacity = eventCapacity; c.supportsLineBreaks = supportsLineBreaks; c.includeROISnapshot = includeROISnapshot
        return c
    }
    func snapshot(_ options: DetecteOptions) -> ScanSettings {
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
        s.lineBreaks = supportsLineBreaks; s.secretSheet = options == .secretSheet
        return s
    }
}
