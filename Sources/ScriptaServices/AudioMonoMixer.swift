import Foundation

public enum AudioMonoMixer {
    /// Mix two mono PCM streams by averaging samples and soft-clipping to [-1, 1].
    /// The longer stream wins on length; missing samples are treated as silence.
    public static func mix(primary: [Float], secondary: [Float]) -> [Float] {
        if primary.isEmpty { return secondary }
        if secondary.isEmpty { return primary }

        let count = max(primary.count, secondary.count)
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let a = i < primary.count ? primary[i] : 0
            let b = i < secondary.count ? secondary[i] : 0
            let mixed = (a + b) * 0.5
            out[i] = max(-1, min(1, mixed))
        }
        return out
    }
}
