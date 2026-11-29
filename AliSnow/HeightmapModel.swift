import Foundation

/// Pure CPU mirror of the GPU bottom-edge heightmap accumulation math (deposit, neighbor diffusion,
/// natural melt decay, and cursor brushing) used for deterministic verification and unit testing.
struct HeightmapAccumulator: Equatable, Sendable {
    private(set) var rawBins: [Float]
    private(set) var smoothedBins: [Float]

    var binCount: Int { rawBins.count }

    init(binCount: Int = 256) {
        let count = max(1, binCount)
        self.rawBins = Array(repeating: 0, count: count)
        self.smoothedBins = Array(repeating: 0, count: count)
    }

    mutating func clear() {
        for i in rawBins.indices {
            rawBins[i] = 0
            smoothedBins[i] = 0
        }
    }

    mutating func deposit(normalizedX: Float, amount: Float) {
        guard !rawBins.isEmpty, amount > 0 else { return }
        let clampedX = max(0, min(0.9999, normalizedX))
        let center = max(0, min(rawBins.count - 1, Int(clampedX * Float(rawBins.count))))
        rawBins[center] = min(1.0, rawBins[center] + amount)
        if center > 0 {
            rawBins[center - 1] = min(1.0, rawBins[center - 1] + amount * 0.52)
        }
        if center + 1 < rawBins.count {
            rawBins[center + 1] = min(1.0, rawBins[center + 1] + amount * 0.52)
        }
    }

    mutating func step(
        deltaTime dt: Float,
        diffuseRate: Float = 0.75,
        decayRate: Float = 0.012,
        cursorNormalizedX: Float? = nil,
        cursorBrushRadiusNormalized: Float = 0.08,
        cursorSpeedBoost: Float = 1.0
    ) {
        let clampedDT = max(0.0001, min(dt, 0.05))
        let snapshot = rawBins
        let count = rawBins.count

        for i in 0..<count {
            let left = snapshot[max(0, i - 1)]
            let right = snapshot[min(count - 1, i + 1)]
            let avgNeighbors = (left + right) * 0.5
            let mixFactor = max(0, min(0.45, diffuseRate * clampedDT))
            var val = snapshot[i] + (avgNeighbors - snapshot[i]) * mixFactor
            val *= exp(-decayRate * clampedDT)

            if let cursorX = cursorNormalizedX, cursorBrushRadiusNormalized > 0 {
                let binX = (Float(i) + 0.5) / Float(count)
                let dx = abs(binX - cursorX)
                if dx < cursorBrushRadiusNormalized {
                    let brush = 1.0 - (dx / cursorBrushRadiusNormalized)
                    val = max(0, val - brush * 1.4 * cursorSpeedBoost * clampedDT)
                }
            }

            val = max(0, min(1.0, val))
            rawBins[i] = val
            let smoothFactor = max(0, min(1.0, 10.0 * clampedDT))
            smoothedBins[i] += (val - smoothedBins[i]) * smoothFactor
        }
    }
}
