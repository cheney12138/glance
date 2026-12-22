import Foundation
import CoreGraphics

/// Pure, deterministic state machine for "Scheme A: Optical Crossfade + Depth Breath"
/// preview card transitions across both Cmd+Tab Panel and Dock preview cards.
///
/// Key optical invariants (2026-12-17 flicker fix):
/// 1. Deliberate switches (`interval >= rapidSweepCooldown`): complementary curves
///    (`easeOutQuad` incoming + `easeInQuad` outgoing over the same `175ms`) keep
///    combined Porter-Duff alpha >= 94% throughout — eliminating mid-swap background bleed.
/// 2. Rapid sweeps (`interval < rapidSweepCooldown` or pre-launch interruption):
///    return `.instantCut` so the active card stays 100% solid and never oscillates
///    `1 → 0 → 0.2 → 0` into a strobe flicker while scanning across apps/windows.
public struct CardOpticalSwapPolicy: Sendable, Equatable {
    public static let incomingDuration: TimeInterval = 0.175
    public static let outgoingDuration: TimeInterval = 0.175
    public static let reducedDuration: TimeInterval = 0.10
    public static let depthScale: CGFloat = 0.965
    public static let outgoingEndScale: CGFloat = 0.97
    public static let frame0StageDelay: TimeInterval = 0.012
    public static let rapidSweepCooldown: TimeInterval = 0.15

    public struct OutgoingSnapshot: Equatable, Sendable {
        public let wid: UInt32
        public let box: CGSize
        public let isMinimized: Bool
        public let startOpacity: Double
        public let startScale: CGFloat

        public init(
            wid: UInt32,
            box: CGSize,
            isMinimized: Bool,
            startOpacity: Double,
            startScale: CGFloat
        ) {
            self.wid = wid
            self.box = box
            self.isMinimized = isMinimized
            self.startOpacity = startOpacity
            self.startScale = startScale
        }
    }

    public enum Action: Equatable, Sendable {
        case none
        /// Rapid sweep / mid-transition interruption: snap active card to 100% solid, clear ghosts.
        case instantCut
        /// Returning from a hidden (0-window) state after a deliberate pause: gentle incoming breath.
        case incomingOnly
        /// Deliberate switch: complementary optical crossfade (outgoing holds strong while incoming rises).
        case crossfade(outgoing: OutgoingSnapshot?)
    }

    private(set) public var currentWID: UInt32 = 0
    private(set) public var currentBox: CGSize = .zero
    private(set) public var currentIsMinimized: Bool = false
    private(set) public var hasBaseline: Bool = false
    private(set) public var returnedFromHidden: Bool = false
    private(set) public var pendingLaunch: Bool = false
    private(set) public var lastSwitchAt: TimeInterval? = nil

    public init() {}

    /// Complementary incoming opacity curve: rises quickly so combined alpha stays >= 94%.
    public static func easeOutQuad(_ t: Double) -> Double {
        let u = 1 - min(max(t, 0), 1)
        return 1 - u * u
    }

    /// Complementary outgoing fade-out progress: stays strong early while incoming builds up.
    public static func easeInQuad(_ t: Double) -> Double {
        let c = min(max(t, 0), 1)
        return c * c
    }

    /// Combined Porter-Duff Source-Over alpha at normalized time `t` in `[0, 1]`.
    public static func combinedAlpha(at t: Double) -> Double {
        let alphaIn = easeOutQuad(t)
        let alphaOut = 1.0 - easeInQuad(t)
        return alphaIn + alphaOut * (1.0 - alphaIn)
    }

    public mutating func resetSession(
        wid: UInt32,
        box: CGSize,
        isHidden: Bool,
        isMinimized: Bool
    ) {
        pendingLaunch = false
        lastSwitchAt = nil
        returnedFromHidden = false
        if isHidden || box.width <= 1 || box.height <= 1 {
            hasBaseline = false
            currentWID = 0
            currentBox = .zero
            currentIsMinimized = false
        } else {
            hasBaseline = true
            currentWID = wid
            currentBox = box
            currentIsMinimized = isMinimized
        }
    }

    public mutating func markAnimationLaunched() {
        pendingLaunch = false
    }

    public mutating func updateCurrentBoxIfMatching(wid: UInt32, box: CGSize) {
        guard hasBaseline, currentWID == wid, box.width > 1, box.height > 1 else { return }
        currentBox = box
    }

    public mutating func onHiddenChanged(
        _ hidden: Bool,
        wid: UInt32,
        box: CGSize,
        isMinimized: Bool,
        now: TimeInterval
    ) -> Action {
        if hidden {
            hasBaseline = false
            currentWID = 0
            currentBox = .zero
            currentIsMinimized = false
            pendingLaunch = false
            returnedFromHidden = true
            lastSwitchAt = now
            return .none
        }

        if returnedFromHidden && box.width > 1 && box.height > 1 {
            let isRapid = isWithinRapidSweep(now: now)
            returnedFromHidden = false
            hasBaseline = true
            currentWID = wid
            currentBox = box
            currentIsMinimized = isMinimized
            lastSwitchAt = now
            if isRapid {
                pendingLaunch = false
                return .instantCut
            }
            pendingLaunch = true
            return .incomingOnly
        }

        if !hasBaseline && box.width > 1 && box.height > 1 {
            hasBaseline = true
            currentWID = wid
            currentBox = box
            currentIsMinimized = isMinimized
        } else if hasBaseline && wid == currentWID && box.width > 1 && box.height > 1 {
            currentBox = box
            currentIsMinimized = isMinimized
        }
        return .none
    }

    public mutating func onWindowChange(
        wid: UInt32,
        box: CGSize,
        isHidden: Bool,
        isMinimized: Bool,
        allowGhost: Bool,
        now: TimeInterval
    ) -> Action {
        if isHidden {
            return onHiddenChanged(true, wid: wid, box: box, isMinimized: isMinimized, now: now)
        }
        guard box.width > 1 && box.height > 1 else { return .none }

        if returnedFromHidden {
            let isRapid = isWithinRapidSweep(now: now)
            returnedFromHidden = false
            hasBaseline = true
            currentWID = wid
            currentBox = box
            currentIsMinimized = isMinimized
            lastSwitchAt = now
            if isRapid {
                pendingLaunch = false
                return .instantCut
            }
            pendingLaunch = true
            return .incomingOnly
        }

        if !hasBaseline {
            hasBaseline = true
            currentWID = wid
            currentBox = box
            currentIsMinimized = isMinimized
            return .none
        }

        if wid == currentWID {
            currentBox = box
            currentIsMinimized = isMinimized
            return .none
        }

        let oldWID = currentWID
        let oldBox = currentBox
        let oldMin = currentIsMinimized
        currentWID = wid
        currentBox = box
        currentIsMinimized = isMinimized

        let isRapid = pendingLaunch || isWithinRapidSweep(now: now)
        lastSwitchAt = now

        if isRapid {
            pendingLaunch = false
            return .instantCut
        }

        pendingLaunch = true
        if !allowGhost {
            return .crossfade(outgoing: nil)
        }

        return .crossfade(
            outgoing: OutgoingSnapshot(
                wid: oldWID,
                box: oldBox,
                isMinimized: oldMin,
                startOpacity: 1.0,
                startScale: 1.0
            )
        )
    }

    private func isWithinRapidSweep(now: TimeInterval) -> Bool {
        guard let prev = lastSwitchAt else { return false }
        return (now - prev) < Self.rapidSweepCooldown
    }
}
