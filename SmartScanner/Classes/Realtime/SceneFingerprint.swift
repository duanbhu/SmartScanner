import Foundation

/// Visual departure requires a substantial pixel change; empty OCR alone is never evidence.
public struct SceneFingerprint {
    public let values: [Double]
    public init(values: [Double]) { self.values = values }
    public func differs(from old: SceneFingerprint?) -> Bool {
        guard let old = old, values.count == old.values.count, !values.isEmpty else { return false }
        let delta = zip(values,old.values).reduce(0.0) { $0+abs($1.0-$1.1) }/Double(values.count)
        return delta > 0.20
    }
}
