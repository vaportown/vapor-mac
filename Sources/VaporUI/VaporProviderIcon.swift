// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Foundation
import os
import SwiftUI
import VaporMacCore

// MARK: - Cross-Platform W3C SVG Path -> `SwiftUI.Path` / `CGPath` Vector Renderer (macOS + iOS)
//
// Template glyphs for Claude, Codex, OpenAI, and Kimi from @lobehub/icons-static-svg v1.95.1 (MIT).
// Renders crisp resolution-independent vectors on BOTH macOS and iOS (zero letter monogram fallback!).

public enum VaporSVGPathParser {
    public enum Segment: Equatable, Sendable {
        case moveTo(CGPoint)
        case lineTo(CGPoint)
        case quadCurve(to: CGPoint, control: CGPoint)
        case curve(to: CGPoint, control1: CGPoint, control2: CGPoint)
        case closeSubpath
    }

    public struct ParsedArtwork: Sendable {
        public let viewBox: CGRect
        public let segments: [Segment]

        public init(viewBox: CGRect, segments: [Segment]) {
            self.viewBox = viewBox
            self.segments = segments
        }

        public func swiftUIPath(in rect: CGRect) -> Path {
            guard rect.width > 0, rect.height > 0, viewBox.width > 0, viewBox.height > 0 else {
                return Path()
            }
            let scale = min(rect.width / viewBox.width, rect.height / viewBox.height)
            let offsetX = rect.minX + (rect.width - viewBox.width * scale) * 0.5 - viewBox.minX * scale
            let offsetY = rect.minY + (rect.height - viewBox.height * scale) * 0.5 - viewBox.minY * scale

            func map(_ p: CGPoint) -> CGPoint {
                CGPoint(x: p.x * scale + offsetX, y: p.y * scale + offsetY)
            }

            var path = Path()
            for seg in segments {
                switch seg {
                case .moveTo(let p):
                    path.move(to: map(p))
                case .lineTo(let p):
                    path.addLine(to: map(p))
                case .quadCurve(let to, let control):
                    path.addQuadCurve(to: map(to), control: map(control))
                case .curve(let to, let c1, let c2):
                    path.addCurve(to: map(to), control1: map(c1), control2: map(c2))
                case .closeSubpath:
                    path.closeSubpath()
                }
            }
            return path
        }
    }

    private enum Token {
        case command(Character)
        case number(CGFloat)
    }

    /// Parses SVG `<path d="...">` strings supporting `M/m`, `L/l`, `H/h`, `V/v`, `C/c`, `S/s`,
    /// `Q/q`, `T/t`, `A/a` (W3C F.6.5 elliptical arc to cubic Bézier), and `Z/z`.
    public static func parse(_ d: String, viewBox: CGRect = CGRect(x: 0, y: 0, width: 24, height: 24)) -> ParsedArtwork {
        let tokens = tokenize(d)
        var segments: [Segment] = []
        segments.reserveCapacity(tokens.count / 2)

        var idx = 0
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var lastCubicControl: CGPoint?
        var lastQuadControl: CGPoint?
        var currentCmd: Character = "M"

        func nextNumber() -> CGFloat? {
            guard idx < tokens.count else { return nil }
            if case .number(let n) = tokens[idx] {
                idx += 1
                return n
            }
            return nil
        }

        func hasMoreNumbers() -> Bool {
            guard idx < tokens.count else { return false }
            if case .number = tokens[idx] { return true }
            return false
        }

        while idx < tokens.count {
            if case .command(let cmd) = tokens[idx] {
                currentCmd = cmd
                idx += 1
            }

            let isRel = currentCmd.isLowercase
            let upper = Character(currentCmd.uppercased())

            if upper == "Z" {
                segments.append(.closeSubpath)
                current = subpathStart
                lastCubicControl = nil
                lastQuadControl = nil
                continue
            }

            repeat {
                switch upper {
                case "M":
                    guard let x = nextNumber(), let y = nextNumber() else { break }
                    let pt = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                    segments.append(.moveTo(pt))
                    current = pt
                    subpathStart = pt
                    lastCubicControl = nil
                    lastQuadControl = nil
                    // Subsequent coordinate pairs after M/m are implicit L/l.
                    currentCmd = isRel ? "l" : "L"

                case "L":
                    guard let x = nextNumber(), let y = nextNumber() else { break }
                    let pt = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                    segments.append(.lineTo(pt))
                    current = pt
                    lastCubicControl = nil
                    lastQuadControl = nil

                case "H":
                    guard let x = nextNumber() else { break }
                    let pt = CGPoint(x: isRel ? current.x + x : x, y: current.y)
                    segments.append(.lineTo(pt))
                    current = pt
                    lastCubicControl = nil
                    lastQuadControl = nil

                case "V":
                    guard let y = nextNumber() else { break }
                    let pt = CGPoint(x: current.x, y: isRel ? current.y + y : y)
                    segments.append(.lineTo(pt))
                    current = pt
                    lastCubicControl = nil
                    lastQuadControl = nil

                case "C":
                    guard let x1 = nextNumber(), let y1 = nextNumber(),
                          let x2 = nextNumber(), let y2 = nextNumber(),
                          let x = nextNumber(), let y = nextNumber() else { break }
                    let ox = isRel ? current.x : 0
                    let oy = isRel ? current.y : 0
                    let c1 = CGPoint(x: ox + x1, y: oy + y1)
                    let c2 = CGPoint(x: ox + x2, y: oy + y2)
                    let end = CGPoint(x: ox + x, y: oy + y)
                    segments.append(.curve(to: end, control1: c1, control2: c2))
                    lastCubicControl = c2
                    lastQuadControl = nil
                    current = end

                case "S":
                    guard let x2 = nextNumber(), let y2 = nextNumber(),
                          let x = nextNumber(), let y = nextNumber() else { break }
                    let ox = isRel ? current.x : 0
                    let oy = isRel ? current.y : 0
                    let c1: CGPoint
                    if let prev = lastCubicControl {
                        c1 = CGPoint(x: 2 * current.x - prev.x, y: 2 * current.y - prev.y)
                    } else {
                        c1 = current
                    }
                    let c2 = CGPoint(x: ox + x2, y: oy + y2)
                    let end = CGPoint(x: ox + x, y: oy + y)
                    segments.append(.curve(to: end, control1: c1, control2: c2))
                    lastCubicControl = c2
                    lastQuadControl = nil
                    current = end

                case "Q":
                    guard let x1 = nextNumber(), let y1 = nextNumber(),
                          let x = nextNumber(), let y = nextNumber() else { break }
                    let ox = isRel ? current.x : 0
                    let oy = isRel ? current.y : 0
                    let ctrl = CGPoint(x: ox + x1, y: oy + y1)
                    let end = CGPoint(x: ox + x, y: oy + y)
                    segments.append(.quadCurve(to: end, control: ctrl))
                    lastQuadControl = ctrl
                    lastCubicControl = nil
                    current = end

                case "T":
                    guard let x = nextNumber(), let y = nextNumber() else { break }
                    let ox = isRel ? current.x : 0
                    let oy = isRel ? current.y : 0
                    let ctrl: CGPoint
                    if let prev = lastQuadControl {
                        ctrl = CGPoint(x: 2 * current.x - prev.x, y: 2 * current.y - prev.y)
                    } else {
                        ctrl = current
                    }
                    let end = CGPoint(x: ox + x, y: oy + y)
                    segments.append(.quadCurve(to: end, control: ctrl))
                    lastQuadControl = ctrl
                    lastCubicControl = nil
                    current = end

                case "A":
                    guard let rx = nextNumber(), let ry = nextNumber(),
                          let xAxisRotation = nextNumber(),
                          let largeArcFlag = nextNumber(),
                          let sweepFlag = nextNumber(),
                          let x = nextNumber(), let y = nextNumber() else { break }
                    let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                    appendArcSegments(
                        from: current,
                        to: end,
                        rx: rx,
                        ry: ry,
                        xAxisRotationDegrees: xAxisRotation,
                        largeArc: largeArcFlag != 0,
                        sweep: sweepFlag != 0,
                        into: &segments
                    )
                    lastCubicControl = nil
                    lastQuadControl = nil
                    current = end

                default:
                    _ = nextNumber()
                }
            } while hasMoreNumbers()
        }

        return ParsedArtwork(viewBox: viewBox, segments: segments)
    }

    // MARK: - W3C F.6.5 / F.6.6 Elliptical Arc -> Cubic Bézier Parameterization

    private static func appendArcSegments(
        from p1: CGPoint,
        to p2: CGPoint,
        rx rawRx: CGFloat,
        ry rawRy: CGFloat,
        xAxisRotationDegrees: CGFloat,
        largeArc: Bool,
        sweep: Bool,
        into segments: inout [Segment]
    ) {
        if p1 == p2 { return }
        var rx = abs(Double(rawRx))
        var ry = abs(Double(rawRy))
        if rx < 1e-7 || ry < 1e-7 {
            segments.append(.lineTo(p2))
            return
        }

        let phi = Double(xAxisRotationDegrees) * .pi / 180.0
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)

        let dx2 = Double(p1.x - p2.x) * 0.5
        let dy2 = Double(p1.y - p2.y) * 0.5
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        var rxSq = rx * rx
        var rySq = ry * ry
        let x1pSq = x1p * x1p
        let y1pSq = y1p * y1p

        let radiiCheck = x1pSq / rxSq + y1pSq / rySq
        if radiiCheck > 1.0 {
            let scale = sqrt(radiiCheck)
            rx *= scale
            ry *= scale
            rxSq = rx * rx
            rySq = ry * ry
        }

        let sign = (largeArc == sweep) ? -1.0 : 1.0
        let denom = rxSq * y1pSq + rySq * x1pSq
        let num = max(0.0, rxSq * rySq - denom)
        let coef = sign * sqrt(denom > 1e-12 ? (num / denom) : 0.0)
        let cxp = coef * (rx * y1p / ry)
        let cyp = coef * -(ry * x1p / rx)

        let cx = cosPhi * cxp - sinPhi * cyp + Double(p1.x + p2.x) * 0.5
        let cy = sinPhi * cxp + cosPhi * cyp + Double(p1.y + p2.y) * 0.5

        func vectorAngle(_ ux: Double, _ uy: Double, _ vx: Double, _ vy: Double) -> Double {
            let dot = ux * vx + uy * vy
            let len = sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
            guard len > 1e-12 else { return 0 }
            let clamped = min(1.0, max(-1.0, dot / len))
            let ang = acos(clamped)
            return (ux * vy - uy * vx) < 0 ? -ang : ang
        }

        let ux = (x1p - cxp) / rx
        let uy = (y1p - cyp) / ry
        let vx = (-x1p - cxp) / rx
        let vy = (-y1p - cyp) / ry

        let theta1 = vectorAngle(1.0, 0.0, ux, uy)
        var dTheta = vectorAngle(ux, uy, vx, vy)
        if !sweep && dTheta > 0 {
            dTheta -= 2.0 * .pi
        } else if sweep && dTheta < 0 {
            dTheta += 2.0 * .pi
        }

        let segmentCount = max(1, Int(ceil(abs(dTheta) / (.pi * 0.5))))
        let delta = dTheta / Double(segmentCount)
        let alpha = (4.0 / 3.0) * tan(delta * 0.25)

        var angle = theta1
        for _ in 0..<segmentCount {
            let nextAngle = angle + delta
            let cos1 = cos(angle)
            let sin1 = sin(angle)
            let cos2 = cos(nextAngle)
            let sin2 = sin(nextAngle)

            let e1x = cos1 - alpha * sin1
            let e1y = sin1 + alpha * cos1
            let e2x = cos2 + alpha * sin2
            let e2y = sin2 - alpha * cos2

            func mapEllipse(_ ex: Double, _ ey: Double) -> CGPoint {
                let sx = ex * rx
                let sy = ey * ry
                return CGPoint(
                    x: cosPhi * sx - sinPhi * sy + cx,
                    y: sinPhi * sx + cosPhi * sy + cy
                )
            }

            let c1 = mapEllipse(e1x, e1y)
            let c2 = mapEllipse(e2x, e2y)
            let endPt = mapEllipse(cos2, sin2)
            segments.append(.curve(to: endPt, control1: c1, control2: c2))
            angle = nextAngle
        }
    }

    // MARK: - Compact SVG Path Tokenizer

    private static func tokenize(_ d: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(d.unicodeScalars)
        var i = 0
        let n = chars.count

        while i < n {
            let c = chars[i]
            if c == " " || c == "," || c == "\t" || c == "\n" || c == "\r" {
                i += 1
                continue
            }
            if CharacterSet.letters.contains(c) && c != "e" && c != "E" {
                tokens.append(.command(Character(c)))
                i += 1
                continue
            }
            // Parse number (`[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?`)
            let start = i
            if chars[i] == "+" || chars[i] == "-" {
                i += 1
            }
            var hasDot = false
            while i < n {
                let ch = chars[i]
                if ch >= "0" && ch <= "9" {
                    i += 1
                } else if ch == "." && !hasDot {
                    hasDot = true
                    i += 1
                } else if (ch == "e" || ch == "E") && i > start {
                    i += 1
                    if i < n && (chars[i] == "+" || chars[i] == "-") {
                        i += 1
                    }
                } else {
                    break
                }
            }
            if i > start {
                let substr = String(String.UnicodeScalarView(chars[start..<i]))
                if let val = Double(substr) {
                    tokens.append(.number(CGFloat(val)))
                }
            } else {
                i += 1
            }
        }
        return tokens
    }
}

// MARK: - Cached Vector Provider Artwork (Shared Across macOS & iOS)

public enum VaporProviderArtwork {
    public static let claudePath = #"M20.998 10.949H24v3.102h-3v3.028h-1.487V20H18v-2.921h-1.487V20H15v-2.921H9V20H7.488v-2.921H6V20H4.487v-2.921H3V14.05H0V10.95h3V5h17.998v5.949zM6 10.949h1.488V8.102H6v2.847zm10.51 0H18V8.102h-1.49v2.847z"#

    public static let codexPath = #"M8.086 .457 a6.105 6.105 0 0 1 3.046 -.415 c1.333 .153 2.521 .72 3.564 1.7 a.117 .117 0 0 0 .107 .029 c1.408 -.346 2.762 -.224 4.061 .366 l.063 .03 l.154 .076 c1.357 .703 2.33 1.77 2.918 3.198 c.278 .679 .418 1.388 .421 2.126 a5.655 5.655 0 0 1 -.18 1.631 a.167 .167 0 0 0 .04 .155 a5.982 5.982 0 0 1 1.578 2.891 c.385 1.901 -.01 3.615 -1.183 5.14 l-.182 .22 a6.063 6.063 0 0 1 -2.934 1.851 a.162 .162 0 0 0 -.108 .102 c-.255 .736 -.511 1.364 -.987 1.992 c-1.199 1.582 -2.962 2.462 -4.948 2.451 c-1.583 -.008 -2.986 -.587 -4.21 -1.736 a.145 .145 0 0 0 -.14 -.032 c-.518 .167 -1.04 .191 -1.604 .185 a5.924 5.924 0 0 1 -2.595 -.622 a6.058 6.058 0 0 1 -2.146 -1.781 c-.203 -.269 -.404 -.522 -.551 -.821 a7.74 7.74 0 0 1 -.495 -1.283 a6.11 6.11 0 0 1 -.017 -3.064 a.166 .166 0 0 0 .008 -.074 a.115 .115 0 0 0 -.037 -.064 a5.958 5.958 0 0 1 -1.38 -2.202 a5.196 5.196 0 0 1 -.333 -1.589 a6.915 6.915 0 0 1 .188 -2.132 c.45 -1.484 1.309 -2.648 2.577 -3.493 c.282 -.188 .55 -.334 .802 -.438 c.286 -.12 .573 -.22 .861 -.304 a.129 .129 0 0 0 .087 -.087 A6.016 6.016 0 0 1 5.635 2.31 C6.315 1.464 7.132 .846 8.086 .457 z m-.804 7.85 a.848 .848 0 0 0 -1.473 .842 l1.694 2.965 l-1.688 2.848 a.849 .849 0 0 0 1.46 .864 l1.94 -3.272 a.849 .849 0 0 0 .007 -.854 l-1.94 -3.393 z m5.446 6.24 a.849 .849 0 0 0 0 1.695 h4.848 a.849 .849 0 0 0 0 -1.696 h-4.848 z"#

    public static let antigravityPath = #"M12 2.2 C14.35 2.2 16.55 6.1 21.35 18.75 C21.85 20.05 21.15 21.35 19.75 21.1 C18.7 20.9 17.85 19.95 17.05 18.55 C15.35 15.4 13.9 13.05 12 13.05 C10.1 13.05 8.65 15.4 6.95 18.55 C6.15 19.95 5.3 20.9 4.25 21.1 C2.85 21.35 2.15 20.05 2.65 18.75 C7.45 6.1 9.65 2.2 12 2.2 Z"#

    public static let geminiPath = #"M12 1.5 C12.55 7.1 16.9 11.45 22.5 12 C16.9 12.55 12.55 16.9 12 22.5 C11.45 16.9 7.1 12.55 1.5 12 C7.1 11.45 11.45 7.1 12 1.5 Z"#

    public static let openaiPath = #"M9.205 8.658v-2.26c0-.19.072-.333.238-.428l4.543-2.616c.619-.357 1.356-.523 2.117-.523 2.854 0 4.662 2.212 4.662 4.566 0 .167 0 .357-.024.547l-4.71-2.759a.797.797 0 0 0 -.856 0l-5.97 3.473zm10.609 8.8V12.06c0-.333-.143-.57-.429-.737l-5.97-3.473 1.95-1.118a.433.433 0 0 1 .476 0l4.543 2.617c1.309.76 2.189 2.378 2.189 3.948 0 1.808-1.07 3.473-2.76 4.163zM7.802 12.703l-1.95-1.142c-.167-.095-.239-.238-.239-.428V5.899c0-2.545 1.95-4.472 4.591-4.472 1 0 1.927.333 2.712.928L8.23 5.067c-.285.166-.428.404-.428.737v6.898zM12 15.128l-2.795-1.57v-3.33L12 8.658l2.795 1.57v3.33L12 15.128zm1.796 7.23c-1 0-1.927-.332-2.712-.927l4.686-2.712c.285-.166.428-.404.428-.737v-6.898l1.974 1.142c.167.095.238.238.238.428v5.233c0 2.545-1.974 4.472-4.614 4.472zm-5.637-5.303l-4.544-2.617c-1.308-.761-2.188-2.378-2.188-3.948A4.482 4.482 0 0 1 4.21 6.327v5.423c0 .333.143.571.428.738l5.947 3.449-1.95 1.118a.432.432 0 0 1 -.476 0zm-.262 3.9c-2.688 0-4.662-2.021-4.662-4.519 0-.19.024-.38.047-.57l4.686 2.71c.286.167.571.167.856 0l5.97-3.448v2.26c0 .19-.07.333-.237.428l-4.543 2.616c-.619.357-1.356.523-2.117.523zm5.899 2.83a5.947 5.947 0 0 0 5.827-4.756C22.287 18.339 24 15.84 24 13.296c0-1.665-.713-3.282-1.998-4.448.119-.5.19-.999.19-1.498 0-3.401-2.759-5.947-5.946-5.947-.642 0-1.26.095-1.88.31A5.962 5.962 0 0 0 10.205 0a5.947 5.947 0 0 0 -5.827 4.757C1.713 5.447 0 7.945 0 10.49c0 1.666.713 3.283 1.998 4.448-.119.5-.19 1-.19 1.499 0 3.401 2.759 5.946 5.946 5.946.642 0 1.26-.095 1.88-.309a5.96 5.96 0 0 0 4.162 1.713z"#

    public static let kimiPath = #"M21.846 0a1.923 1.923 0 1 1 0 3.846H20.15a.226.226 0 0 1 -.227 -.226V1.923C19.923 .861 20.784 0 21.846 0z M11.065 11.199l7.257 -7.2c.137 -.136 .06 -.41 -.116 -.41H14.3a.164 .164 0 0 0 -.117 .051l-7.82 7.756c-.122 .12 -.302 .013 -.302 -.179V3.82c0 -.127 -.083 -.23 -.185 -.23H3.186c-.103 0 -.186 .103 -.186 .23V19.77c0 .128 .083 .23 .186 .23h2.69c.103 0 .186 -.102 .186 -.23v-3.25c0 -.069 .025 -.135 .069 -.178l2.424 -2.406a.158 .158 0 0 1 .205 -.023l6.484 4.772a7.677 7.677 0 0 0 3.453 1.283c.108 .012 .2 -.095 .2 -.23v-3.06c0 -.117 -.07 -.212 -.164 -.227a5.028 5.028 0 0 1 -2.027 -.807l-5.613 -4.064c-.117 -.078 -.132 -.279 -.028 -.381z"#

    private static let claudeParsed = VaporSVGPathParser.parse(claudePath)
    private static let codexParsed = VaporSVGPathParser.parse(
        codexPath,
        viewBox: CGRect(x: -1.4, y: -1.4, width: 26.8, height: 26.8)
    )
    private static let antigravityParsed = VaporSVGPathParser.parse(antigravityPath)
    private static let geminiParsed = VaporSVGPathParser.parse(geminiPath)
    private static let openaiParsed = VaporSVGPathParser.parse(openaiPath)
    private static let kimiParsed = VaporSVGPathParser.parse(kimiPath)

    public static func parsedArtwork(for provider: ProviderKind) -> VaporSVGPathParser.ParsedArtwork? {
        switch provider {
        case .claude:
            return claudeParsed
        case .codex:
            return codexParsed
        case .antigravity:
            return antigravityParsed
        case .unknown(let raw):
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "gemini": return geminiParsed
            case "openai": return openaiParsed
            case "kimi": return kimiParsed
            default: return nil
            }
        }
    }
}

struct VaporProviderVectorShape: Shape {
    private let artwork: VaporSVGPathParser.ParsedArtwork
    private let frame: CGRect
    private let fitted: Path

    init(artwork: VaporSVGPathParser.ParsedArtwork, size: CGFloat) {
        self.artwork = artwork
        frame = CGRect(x: 0, y: 0, width: size, height: size)
        fitted = artwork.swiftUIPath(in: frame)
    }

    func path(in rect: CGRect) -> Path {
        // Hover hit tests reuse the fitted mark. SwiftUI can round a fractional frame to pixels.
        rect == frame ? fitted : artwork.swiftUIPath(in: rect)
    }
}

// MARK: - Bare Vector Provider Mark (`12-14pt`, Crisp Vector Path on Both macOS & iOS)

public struct VaporProviderIcon: View {
    public init(provider: ProviderKind, size: CGFloat = 12.5, tint: Color? = nil) {
        self.provider = provider
        self.size = size
        self.tint = tint
    }
    let provider: ProviderKind
    var size: CGFloat = 12.5
    var tint: Color?

    public var body: some View {
        let resolvedTint = tint ?? VaporTheme.providerColor(provider)
        if let artwork = VaporProviderArtwork.parsedArtwork(for: provider) {
            VaporProviderVectorShape(artwork: artwork, size: size)
                .fill(resolvedTint, style: FillStyle(eoFill: true, antialiased: true))
                .frame(width: size, height: size)
        } else {
            Text(VaporTheme.providerGlyph(provider))
                .font(VaporFont.bold(size * 0.85))
                .foregroundStyle(resolvedTint)
                .frame(width: size, height: size)
        }
    }
}

// MARK: - Diagonal Micro-Hatch Texture (Used for Heavy / Frontier Model Tier Chips)

private struct VaporDiagonalHatchShape: Shape {
    var spacing: CGFloat = 4.5

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 0, rect.height > 0, spacing > 1 else { return path }
        let span = rect.width + rect.height
        var offset: CGFloat = -rect.height
        while offset <= span {
            path.move(to: CGPoint(x: rect.minX + offset, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX + offset + rect.height, y: rect.minY))
            offset += spacing
        }
        return path
    }
}

// MARK: - Orthogonal Model Size / Tier Schematic Badge (`VaporModelTierBadge`)

public struct VaporModelTierBadge: View {
    public init(descriptor: TaskModelDescriptor, provider: ProviderKind) {
        self.descriptor = descriptor
        self.provider = provider
    }
    let descriptor: TaskModelDescriptor
    let provider: ProviderKind

    private static let barHeights: [CGFloat] = [4.0, 6.2, 8.5]

    public var body: some View {
        let tint = VaporTheme.providerColor(provider)
        let weight = descriptor.weight

        HStack(spacing: 4.5) {
            HStack(alignment: .bottom, spacing: 1.5) {
                ForEach(0..<3, id: \.self) { index in
                    let isLit = index < weight.filledBars
                    RoundedRectangle(cornerRadius: 0.75, style: .continuous)
                        .fill(isLit ? tint : VaporTheme.inactiveInk.opacity(0.32))
                        .frame(width: 2.0, height: Self.barHeights[index])
                }
            }
            .frame(height: 8.5, alignment: .bottom)

            Text(descriptor.shortLabel)
                .font(VaporFont.regular(10))
                .foregroundStyle(weight == .light ? VaporTheme.inkMuted : VaporTheme.ink.opacity(0.92))
                .lineLimit(1)
        }
        .padding(.horizontal, 5.5)
        .padding(.vertical, 2)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(fillColor(tint: tint, weight: weight))

                if weight == .heavy {
                    VaporDiagonalHatchShape(spacing: 3.6)
                        .stroke(tint.opacity(0.24), lineWidth: 0.65)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
        }
        .overlay {
            if weight == .light {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(
                        tint.opacity(0.32),
                        style: StrokeStyle(lineWidth: 0.6, dash: [2.2, 1.6])
                    )
            } else {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(
                        borderColor(tint: tint, weight: weight),
                        lineWidth: weight == .heavy ? 0.75 : 0.5
                    )
            }
        }
        .help(descriptor.tooltip)
    }

    private func fillColor(tint: Color, weight: ModelWeight) -> Color {
        switch weight {
        case .heavy:
            return tint.opacity(0.15)
        case .standard:
            return tint.opacity(0.08)
        case .light:
            return Color.clear
        }
    }

    private func borderColor(tint: Color, weight: ModelWeight) -> Color {
        switch weight {
        case .heavy:
            return tint.opacity(0.46)
        case .standard:
            return tint.opacity(0.25)
        case .light:
            return VaporTheme.rule
        }
    }
}
