// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The reviewed subset of local 'vapor health --json' v1. Unknown keys stay out of the view and the draft.
/// spec[impl health.sample.evidence] spec[impl health.development.revisions]
struct LocalHealthReport: Decodable {
    struct Row: Equatable {
        let label: String
        let value: String

        init(_ label: String, _ value: String) {
            self.label = label
            self.value = value
        }
    }

    struct Distribution: Decodable {
        let count: UInt64
        let p50, p95: UInt64?
        let min, max: UInt64?
        let mean: Double?

        var samples: String { count == 1 ? "1 sample" : "\(count) samples" }
        var rate: String? {
            guard count > 0, let p50, let p95, p50 <= p95, count > 1 || p50 == p95 else { return nil }
            guard count > 1 else { return "\(p50) tokens/s · \(samples)" }
            let median = "\(p50) tokens/s median"
            guard let min, let max, let mean, min <= p50, p95 <= max,
                  (Double(min)...Double(max)).contains(mean) else { return "\(median) · \(samples)" }
            let average = mean.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).precision(.fractionLength(0...2)))
            return "\(median) · \(average) mean · \(min) to \(max) · \(samples)"
        }

        var timing: String? {
            guard count > 0, let p50, let p95, p50 <= p95 else { return nil }
            if count == 1 { return p50 == p95 ? "\(p50) ms · \(samples)" : nil }
            return "\(p50) ms median · \(p95) ms p95 · \(samples)"
        }

        func bounded(by upper: Distribution?) -> String? {
            guard let upper, count > 0, upper.count == count,
                  let low = p50, let high = upper.p50, let tailLow = p95, let tailHigh = upper.p95,
                  low <= high, tailLow <= tailHigh, low <= tailLow, high <= tailHigh else { return nil }
            if count == 1 {
                guard low == tailLow, high == tailHigh else { return nil }
                return "\(low) to \(high) ms · \(samples)"
            }
            return "\(low) to \(high) ms median · \(tailLow) to \(tailHigh) ms p95 · \(samples)"
        }
    }

    struct Fraction: Decodable {
        let numerator, denominator: UInt64
        var evidence: String? {
            guard denominator > 0, numerator <= denominator else { return nil }
            return "\(numerator) of \(denominator)"
        }

        var percentage: String? {
            guard denominator > 0, numerator <= denominator else { return nil }
            if numerator == 0 { return "0%" }
            if numerator == denominator { return "100%" }
            let percent = Double(numerator) * 100 / Double(denominator)
            if percent < 0.1 { return "<0.1%" }
            if percent > 99.9 { return ">99.9%" }
            return percent.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).precision(.fractionLength(0...1))) + "%"
        }
    }

    struct Approvals: Decodable {
        let auto, review, off, waiting, failed, approved, reachedPerson, answered, declined, withdrawn: UInt64
        let reviewing: UInt64?
        let autonomy: Fraction
        let technicalFailure: Fraction?
        let causes: [String: UInt64]?
        let reviewMs, personMs: Distribution

        // Older Health reports have the overall review and person times only.
        let intervention, withdrawal: Fraction?
        private let withdrawnAt, withdrawnOn, unreadableByReason: Breakdown?
        let oldestReviewAgeSecs, oldestWaitAgeSecs, untimed, answerExpired: UInt64?
        let autoReviewMs, queueMs, lookupMs, judgeMs, verdictDeliveryMs: Distribution?
        let verdictToWriteMs, requestToWriteMs, acceptanceMs, withdrawnMs: Distribution?

        // Both the live rate and the matched builds count automatic approvals and Auto handoffs.
        var autoHandoffs: Fraction? {
            guard let share = intervention, share.denominator == autonomy.denominator,
                  share.denominator <= auto, share.numerator <= share.denominator,
                  share.numerator <= reachedPerson,
                  share.denominator - share.numerator == autonomy.numerator else { return nil }
            return share
        }

        // A malformed optional breakdown must not hide the other measurements.
        // Only show known labels that account for the entire reported count.
        private struct Breakdown: Decodable {
            let counts: [String: UInt64]?

            init(from decoder: Decoder) {
                counts = try? decoder.singleValueContainer().decode([String: UInt64].self)
            }

            func text(total: UInt64, labels: [(String, String)], showUnmeasured: Bool = false,
                      format: (UInt64, String) -> String) -> String? {
                guard let counts, total > 0, showUnmeasured || counts["unmeasured"] != total else { return nil }
                var remaining = total
                var parts: [String] = []
                for (key, label) in labels {
                    guard let count = counts[key], count > 0 else { continue }
                    guard count <= remaining else { return nil }
                    remaining -= count
                    parts.append(format(count, label))
                }
                guard remaining == 0, parts.count == counts.count else { return nil }
                return parts.joined(separator: " · ")
            }
        }

        // spec[impl health.review.outcomes] spec[impl health.sample.evidence]
        func unreadableRequests(total: UInt64) -> Row? {
            guard let count = causes?["unreadable"], count <= reachedPerson, reachedPerson <= total else { return nil }
            let detail = unreadableByReason?.text(total: count, labels: [
                ("wrap_limit", "Ambiguous line breaks"), ("hidden_lines", "Hidden lines"),
                ("other", "Other reasons"), ("unmeasured", "No detail recorded")
            ]) { "\($1) (\($0))" }
            return detail.map { Row("Unreadable requests", $0) }
        }

        // Each withdrawal has one stage and one closing event. Both cover every mode.
        // spec[impl health.review.outcomes]
        func withdrawalDetails(total: UInt64) -> [Row] {
            guard withdrawn > 0, withdrawn <= total else { return [] }
            let stages = withdrawnAt?.text(total: withdrawn, labels: [
                ("before_lookup", "before lookup"), ("in_review", "in review"),
                ("after_verdict", "after verdict"), ("after_write", "after Enter"),
                ("after_handoff", "after handoff"), ("unmeasured", "without a measured stage")
            ], showUnmeasured: true) { "\($0) \($1)" }
            let events = withdrawnOn?.text(total: withdrawn, labels: [
                ("client_moved_on", "Client moved on"), ("different_request", "Another request appeared"),
                ("menu_disappeared", "Menu disappeared"), ("other_dialog", "Another dialog appeared"),
                ("client_exited", "Client exited"), ("client_switched", "Session switched clients"),
                ("interrupted", "Session ended without a complete screen"), ("session_ended", "Session ended before a final report"),
                ("unmeasured", "No closing event recorded")
            ]) { "\($1) (\($0))" }
            var rows: [Row] = []
            if let stages { rows.append(Row("Withdrawals across all modes", stages)) }
            if let events {
                rows.append(Row(stages == nil ? "Withdrawal events across all modes" : "Closing events for those requests", events))
            }
            return rows
        }

        // Only these labels, never an arbitrary key from the CLI, may enter a draft.
        var reasons: [String] {
            guard let causes else { return [] }
            let labels = [
                ("judge_timeout", "Review timed out"), ("judge_unavailable", "Reviewer unavailable"),
                ("delivery_failed", "Delivery failed"), ("client_ignored", "Client ignored approval"),
                ("judge_asked", "Reviewer asked"), ("fixed_rule", "Fixed rule"),
                ("review_only", "Review mode"), ("disabled", "Automatic review off"),
                ("unreadable", "Unreadable request"), ("repeated_request", "Repeated request"),
                ("person_took_over", "Person took over")
            ]
            return labels.compactMap { key, label in
                guard let count = causes[key], count > 0 else { return nil }
                return "\(label) (\(count))"
            }
        }
    }

    // spec[impl health.review.outcomes] spec[impl health.sample.evidence]
    struct ApprovalTiming {
        let handoffs, withdrawals: Row?
        let reviewTime: Row?
        let untimed: Row?
        let observations: [Row]
        let intervals: [Row]

        init?(_ window: Window, for target: LocalHealthContext.Target) {
            switch target {
            case .session, .mac: break
            case .harness, .mission: return nil
            }
            let a = window.approvals
            guard let total = window.approvalCount, total > 0 else { return nil }

            // The denominator is approved automatically + reached a person in Auto.
            // Review, Off, and outstanding requests do not belong in the fraction.
            if let share = a.autoHandoffs, let count = share.evidence, let percent = share.percentage {
                handoffs = Row("Handed to you in Auto", "\(count) · \(percent)")
            } else { handoffs = nil }
            if let share = window.autoWithdrawals, let count = share.evidence, let percent = share.percentage {
                withdrawals = Row("Withdrawn in Auto", "\(count) closed · \(percent)")
            } else { withdrawals = nil }

            func time(_ title: String, _ value: Distribution?, limit: UInt64) -> Row? {
                guard let value, value.count <= limit, let timing = value.timing else { return nil }
                return Row(title, timing)
            }
            var status: [Row] = []
            if let age = a.oldestReviewAgeSecs, let reviewing = a.reviewing, reviewing > 0, reviewing <= total {
                status.append(Row("Oldest review observation", "\(age) s old"))
            }
            if let age = a.oldestWaitAgeSecs, a.waiting > 0, a.waiting <= total {
                status.append(Row("Oldest wait observation", "\(age) s old"))
            }
            if let expired = a.answerExpired, expired > 0, expired <= total {
                status.append(Row("Expired before Enter", String(expired)))
            }
            if let row = a.unreadableRequests(total: total) { status.append(row) }
            status += a.withdrawalDetails(total: total)
            observations = status
            let recorded = a.untimed.map { $0 <= total && a.reviewMs.count == total - $0 } ?? true
            if recorded, let missing = a.untimed, missing > 0 {
                untimed = Row("Without a review time", "\(missing) of \(total) \(total == 1 ? "request" : "requests")")
            } else { untimed = nil }
            let reviews = recorded && a.reviewMs.count <= total ? a.reviewMs.count : 0
            let stages = [
                time("Approved in Auto", a.autoReviewMs, limit: min(a.autonomy.numerator, a.auto, a.approved, reviews)),
                time("Queue", a.queueMs, limit: total),
                time("Harness lookup", a.lookupMs, limit: total),
                time("Judge and retries", a.judgeMs, limit: total),
                time("Verdict delivery", a.verdictDeliveryMs, limit: total),
                time("Verdict to Enter", a.verdictToWriteMs, limit: total),
                time("Request to Enter", a.requestToWriteMs, limit: total),
                time("Client acceptance", a.acceptanceMs, limit: min(a.approved, total)),
                time("Request to withdrawal", a.withdrawnMs, limit: min(a.withdrawn, total))
            ].compactMap { $0 }
            reviewTime = time("Review time", a.reviewMs, limit: reviews)
            intervals = stages + [time("Handoff to answer", a.personMs, limit: min(a.reachedPerson, total))].compactMap { $0 }
            guard handoffs != nil || withdrawals != nil || a.untimed != nil || !observations.isEmpty || !stages.isEmpty else { return nil }
        }
    }

    struct Dispatches: Decodable {
        let attached, output, failed, rejected, unconfirmed: UInt64
        let failure: Fraction?
        let admissionMs, paneMs: Distribution?
        let wrapperMs, firstModelOutputLowerMs, firstModelOutputUpperMs: Distribution
        let clientToHostMs, submitToOutputLowerMs, submitToOutputUpperMs: Distribution?
    }

    struct Switches: Decodable {
        let continued, unconfirmed, failed, exhausted: UInt64
        let withdrawn: UInt64?
        let failure: Fraction?
        let failedMs, selectionMs, preparationMs, admissionMs: Distribution?
        let continuedMs: Distribution
    }

    struct AccountChanges: Decodable {
        let failed, wrongAccount, refused, unconfirmed: UInt64
        let verified: UInt64?
        let failure: Fraction?
        let verifiedMs, failedMs, checkMs, authenticationMs, verificationMs: Distribution?
    }

    struct Output: Decodable {
        let firstTokenMs, tokensPerSecond: Distribution
        let effectiveApiTokensPerSecond: Distribution?
        let generationMs: UInt64?
        let codexTurns: CodexTurns?

        private enum CodingKeys: CodingKey {
            case firstTokenMs, tokensPerSecond, effectiveApiTokensPerSecond, generationMs, codexTurns
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            firstTokenMs = try values.decode(Distribution.self, forKey: .firstTokenMs)
            tokensPerSecond = try values.decode(Distribution.self, forKey: .tokensPerSecond)
            effectiveApiTokensPerSecond = try values.decodeIfPresent(Distribution.self, forKey: .effectiveApiTokensPerSecond)
            // A missing or incomplete optional breakdown leaves the rest of Health usable.
            generationMs = try? values.decode(UInt64.self, forKey: .generationMs)
            codexTurns = try? values.decode(CodexTurns.self, forKey: .codexTurns)
        }
    }

    // These durations partition matched Codex turns. Screen labels use a separate clock.
    // spec[impl health.session.work] spec[impl health.sample.evidence]
    struct CodexTurns: Decodable {
        let count, toolOnlyMs, messageOnlyMs, overlapMs, otherMs: UInt64
        static let note = "Pending calls can include approval waits. Model time remains unknown."

        func rows(measured: UInt64, generationMs: UInt64) -> [Row] {
            let (messages, overflow) = messageOnlyMs.addingReportingOverflow(overlapMs)
            // Each measured turn contributes positive output time, including turns without timed calls.
            guard count > 0, count <= measured, !overflow, messages >= count,
                  messages <= generationMs, generationMs - messages >= measured - count,
                  count < measured || messages == generationMs else { return [] }
            let phases = [("Calls pending only", toolOnlyMs), ("Message output only", messageOnlyMs),
                          ("Calls and output together", overlapMs), ("Other turn time", otherMs)]
            var total: UInt64 = 0
            for (_, duration) in phases {
                guard duration <= UInt64.max - total else { return [] }
                total += duration
            }
            // The checked sum includes both values. Each match has at least one millisecond of calls.
            guard toolOnlyMs + overlapMs >= count else { return [] }
            var rows = [Row("Codex turns with timed calls", "\(count) of \(measured) with measured output"),
                        Row("Matched turn time", "\(total) ms")]
            for (label, duration) in phases {
                guard let share = Fraction(numerator: duration, denominator: total).percentage else { return [] }
                rows.append(Row(label, "\(duration) ms · \(share)"))
            }
            return rows
        }
    }

    struct Work: Decodable {
        let toolMs, modelMs, unknownMs: UInt64
        let toolShare, modelShare: Fraction?

        var activity: String {
            let (known, overflow) = toolMs.addingReportingOverflow(modelMs)
            let (total, excess) = known.addingReportingOverflow(unknownMs)
            // Show the unclassified share only when the reported fractions agree
            // on the same clock. An absent status is not a measured zero.
            let consistent = !overflow && !excess && toolShare?.numerator == toolMs
                && modelShare?.numerator == modelMs && toolShare?.denominator == total
                && modelShare?.denominator == total
            let phases = [(toolMs, "tools"), (modelMs, "thinking"), (unknownMs, "unclassified")]
            return phases.compactMap { milliseconds, label -> String? in
                guard milliseconds > 0 else { return nil }
                let time: String
                if milliseconds < 60_000 {
                    let seconds = Double(milliseconds) / 1000
                    time = seconds.formatted(.number.locale(Locale(identifier: "en_US_POSIX"))) + "s"
                } else {
                    time = Duration.milliseconds(milliseconds).formatted(
                        .units(allowed: [.hours, .minutes, .seconds], width: .narrow,
                               maximumUnitCount: 2).locale(Locale(identifier: "en_US_POSIX"))
                    )
                }
                let value = "\(time) \(label)"
                guard consistent, let share = Fraction(numerator: milliseconds, denominator: total).percentage else { return value }
                return "\(value) (\(share))"
            }.joined(separator: " · ")
        }
    }
    struct Fuel: Decodable {
        let userMicrofuel, systemMicrofuel, unknownMicrofuel: UInt64
        let systemShareOfClassified: Fraction?

        var classifiedShare: String? {
            let (classified, overflow) = userMicrofuel.addingReportingOverflow(systemMicrofuel)
            guard !overflow, let share = systemShareOfClassified, share.numerator == systemMicrofuel,
                  share.denominator == classified, let percent = share.percentage,
                  let count = share.evidence else { return nil }
            return "\(percent) · \(count) microfuel"
        }
    }

    struct Window: Decodable {
        let build: String
        let observations: UInt64
        let approvals: Approvals
        let dispatches: Dispatches
        let switches: Switches
        let accountChanges: AccountChanges
        let output: Output
        let work: Work
        let fuel: Fuel

        var codexTurnTime: [Row] {
            let measured = output.tokensPerSecond.count
            guard measured <= observations, let turns = output.codexTurns, let generation = output.generationMs else { return [] }
            return turns.rows(measured: measured, generationMs: generation)
        }

        // spec[impl health.review.outcomes]
        var approvalCount: UInt64? {
            let a = approvals
            guard a.auto <= observations, a.review <= observations - a.auto,
                  a.off <= observations - a.auto - a.review else { return nil }
            return a.auto + a.review + a.off
        }

        // Auto includes open requests. The withdrawal rate counts only closed requests.
        // Check the subset against the host's totals before using it in either view.
        // spec[impl health.review.outcomes]
        var autoWithdrawals: Fraction? {
            let a = approvals
            guard let total = approvalCount, let share = a.withdrawal,
                  share.numerator <= share.denominator, share.denominator <= a.auto,
                  share.numerator <= a.withdrawn, a.withdrawn <= total,
                  a.approved <= total, a.answered <= total, a.declined <= total else { return nil }
            // The decoder limits each window to 8,192 observations.
            let answered = a.approved + a.answered + a.declined
            let closed = answered + a.withdrawn
            let answeredInAuto = share.denominator - share.numerator
            guard closed <= total, a.waiting <= total - closed, (a.reviewing ?? 0) <= total - closed - a.waiting,
                  answeredInAuto <= answered, a.autonomy.numerator <= answeredInAuto,
                  closed - share.denominator <= total - a.auto else { return nil }
            return share
        }

        // Only a confirmed outcome belongs in the denominator. A duration can describe
        // an earlier stage. Never count timings, refusals, or missing confirmations here.
        // spec[impl health.delivery.outcomes] spec[impl health.sample.evidence]
        private func confirmed(_ rate: Fraction?, failed: [UInt64], succeeded: [UInt64]) -> Fraction? {
            // The decoder bounds observations to 8,192. Check the counts before adding them.
            guard let rate, rate.denominator > 0, rate.denominator <= observations,
                  failed.allSatisfy({ $0 <= observations }), succeeded.allSatisfy({ $0 <= observations }),
                  rate.numerator == failed.reduce(0, +),
                  rate.denominator == rate.numerator + succeeded.reduce(0, +) else { return nil }
            return rate
        }

        private var dispatchFailure: Fraction? {
            confirmed(dispatches.failure, failed: [dispatches.failed], succeeded: [dispatches.attached, dispatches.output])
        }

        private var switchFailure: Fraction? {
            confirmed(switches.failure, failed: [switches.failed], succeeded: [switches.continued])
        }

        private func outcome(_ label: String, _ rate: Fraction, unit: String = "confirmed outcome") -> Row {
            Row(label, "\(rate.numerator) of \(rate.denominator) \(unit)\(rate.denominator == 1 ? "" : "s")")
        }

        // spec[impl health.delivery.outcomes] spec[impl health.review.outcomes]
        var attention: [Row] {
            func observed(_ label: String, _ count: UInt64, _ fraction: Fraction? = nil, _ unit: String = "confirmed outcome") -> Row? {
                guard count > 0 else { return nil }
                guard let fraction, fraction.numerator == count, fraction.evidence != nil else {
                    return Row(label, String(count))
                }
                return outcome(label, fraction, unit: unit)
            }
            return [
                observed("Last seen waiting for a person", approvals.waiting),
                observed("Failed dispatches", dispatches.failed, dispatchFailure),
                observed("Failed switches", switches.failed, switchFailure),
                observed("Review errors", approvals.failed, approvals.technicalFailure, "attempt"),
                observed("Wrong sign-in after change", accountChanges.wrongAccount),
                observed("Failed sign-in changes", accountChanges.failed),
                observed("Unconfirmed dispatches", dispatches.unconfirmed),
                observed("Rejected dispatches", dispatches.rejected),
                observed("Unconfirmed switches", switches.unconfirmed),
                observed("No replacement available", switches.exhausted),
                observed("Unconfirmed sign-in changes", accountChanges.unconfirmed),
                observed("Refused sign-in changes", accountChanges.refused)
            ].compactMap { $0 }
        }

        var hostLatency: String? {
            dispatches.firstModelOutputLowerMs.bounded(by: dispatches.firstModelOutputUpperMs)
        }

        var timing: [Row] { timings(includingApprovals: true) }

        func timings(includingApprovals: Bool) -> [Row] {
            let values: [(String, String?)] = [
                ("Escalation to answer", includingApprovals ? approvals.personMs.timing : nil),
                ("CLI submission to first token", dispatches.submitToOutputLowerMs?.bounded(by: dispatches.submitToOutputUpperMs)),
                ("Host receipt to first token", hostLatency),
                ("Client first token", output.firstTokenMs.timing),
                ("CLI submission to host", dispatches.clientToHostMs?.timing),
                ("Dispatch admission", dispatches.admissionMs?.timing),
                ("Pane startup", dispatches.paneMs?.timing),
                ("Host receipt to wrapper", dispatches.wrapperMs.timing),
                ("Review time", includingApprovals ? approvals.reviewMs.timing : nil),
                ("Switch to continuation", switches.continuedMs.timing),
                ("Failed switch", switches.failedMs?.timing),
                ("Switch selection", switches.selectionMs?.timing),
                ("Switch preparation", switches.preparationMs?.timing),
                ("Switch admission", switches.admissionMs?.timing),
                ("Verified sign-in change", accountChanges.verifiedMs?.timing),
                ("Failed or incorrect sign-in", accountChanges.failedMs?.timing),
                ("Initial sign-in check", accountChanges.checkMs?.timing),
                ("Authentication", accountChanges.authenticationMs?.timing),
                ("Verification", accountChanges.verificationMs?.timing)
            ]
            return values.compactMap { label, value in value.map { Row(label, $0) } }
        }

        // spec[impl health.session.work] spec[impl health.fuel.purpose] spec[impl health.inference.throughput]
        var details: [Row] {
            var rows: [Row] = []
            let auto = approvals.autonomy
            if let share = auto.percentage, auto.denominator <= approvals.auto {
                rows.append(Row("Autonomy in Auto", "\(share) · \(auto.numerator) approved automatically · \(auto.denominator - auto.numerator) reached a person"))
            }
            if approvals.reachedPerson > 0 {
                rows.append(Row("All modes", "\(approvals.reachedPerson) reached a person · \(approvals.answered) answered"))
                let reasons = approvals.reasons
                if !reasons.isEmpty { rows.append(Row("Reported reasons", reasons.joined(separator: " · "))) }
            }
            if approvals.auto > 0 || approvals.review > 0 || approvals.off > 0 {
                rows.append(Row("Approval modes", "\(approvals.auto) auto · \(approvals.review) review · \(approvals.off) off"))
                if let count = approvals.reviewing, count > 0 { rows.append(Row("Under review", String(count))) }
                if approvals.declined > 0 { rows.append(Row("Declined requests", String(approvals.declined))) }
                if approvals.withdrawn > 0 { rows.append(Row("Withdrawn requests", String(approvals.withdrawn))) }
            }
            if dispatches.failed == 0, let dispatchFailure {
                rows.append(outcome("Failed dispatches", dispatchFailure))
            }
            if dispatches.attached > 0 || dispatches.output > 0 {
                rows.append(Row("Attached sessions", "\(dispatches.output) with first token timing · \(dispatches.attached) without"))
            }
            if switches.failed == 0, let switchFailure {
                rows.append(outcome("Failed switches", switchFailure))
            }
            if switches.continued > 0 { rows.append(Row("Confirmed continuations", String(switches.continued))) }
            if let count = switches.withdrawn, count > 0 { rows.append(Row("Withdrawn switches", String(count))) }
            if let verified = accountChanges.verified,
               let count = confirmed(accountChanges.failure, failed: [accountChanges.failed, accountChanges.wrongAccount],
                                     succeeded: [verified])?.evidence {
                rows.append(Row("Sign-in changes", "\(count) failed or used the wrong sign-in"))
            }
            if work.toolMs > 0 || work.modelMs > 0 || work.unknownMs > 0 {
                rows.append(Row("Reported activity", work.activity))
            }
            if let rate = output.tokensPerSecond.rate { rows.append(Row("Message output", rate)) }
            if let rate = output.effectiveApiTokensPerSecond?.rate { rows.append(Row("Summary API output", rate)) }
            if fuel.userMicrofuel > 0 || fuel.systemMicrofuel > 0 || fuel.unknownMicrofuel > 0 {
                if let share = fuel.classifiedShare {
                    rows.append(Row("System share of classified Fuel", share))
                }
                rows.append(Row("Measured microfuel", "\(fuel.userMicrofuel) Mission work · \(fuel.systemMicrofuel) summaries · \(fuel.unknownMicrofuel) unclassified"))
            }
            return rows
        }
    }

    // spec[impl health.development.revisions] spec[impl health.review.outcomes]
    struct Comparison: Decodable {
        static let handoffMetric = "auto_review_intervention"
        static let withdrawalMetric = "auto_review_withdrawal"
        let metric, signal, unit: String
        let perBuild: UInt64
        let previous, current: Double

        // A matched sample can omit both successes and failures. It cannot
        // contain more of either than the current window measured.
        // spec[impl health.development.revisions]
        func fits(_ share: Fraction) -> Bool {
            func count(_ percent: Double) -> UInt64? {
                let n = percent * Double(perBuild) / 100
                // The host sends the unrounded percentage. Allow for a floating-point round trip.
                guard abs(n - n.rounded()) < 1e-8 else { return nil }
                return UInt64(exactly: n.rounded())
            }
            guard perBuild <= share.denominator, share.numerator <= share.denominator,
                  count(previous) != nil, let included = count(current), included <= perBuild else { return false }
            return included <= share.numerator && perBuild - included <= share.denominator - share.numerator
        }

        var note: Row? {
            let names = [
                "switch_latency": "Switch to continuation", "switch_failure": "Switch failures",
                "account_latency": "Verified sign-in change", "account_failure": "Sign-in change failures",
                "dispatch_admission": "Dispatch admission", "dispatch_wrapper": "Wrapper attachment",
                "dispatch_failure": "Dispatch failures", "auto_review_failure": "Automatic review errors",
                "auto_review_latency": "Approved in Auto", Self.handoffMetric: "Handed to you in Auto",
                Self.withdrawalMetric: "Withdrawn in Auto"
            ]
            let approvalRate = metric == Self.handoffMetric || metric == Self.withdrawalMetric
            let percentage = approvalRate || metric.hasSuffix("_failure")
            let rateUnit = switch metric {
            case Self.handoffMetric: "intervention_percent"
            case Self.withdrawalMetric: "withdrawal_percent"
            default: "failure_percent"
            }
            guard let title = names[metric], perBuild > 0,
                  unit == (percentage ? rateUnit : "median_ms"),
                  previous.isFinite, current.isFinite, previous >= 0, current >= 0,
                  !percentage || (previous <= 100 && current <= 100) else { return nil }
            if approvalRate {
                guard (signal == "too_few") == (perBuild < 20),
                      signal != "improved" || current < previous,
                      signal != "review" || current > previous else { return nil }
            }
            let sample = "\(perBuild) per build"
            if signal == "too_few" { return Row(title, "Too few samples · \(sample)") }
            guard perBuild >= 20,
                  let meaning = ["review": "Review", "improved": "Improved", "overlap": "Ranges overlap"][signal] else { return nil }
            let suffix = percentage ? "%" : " ms median"
            let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
            return Row(title, "\(meaning) · \(previous.formatted(format))\(suffix) to \(current.formatted(format))\(suffix) · \(sample)")
        }
    }

    struct Previous: Decodable { let build: String; let observations: UInt64 }

    struct Development: Decodable {
        let enabled: Bool
        let atSecs, retentionSecs, maxObservations, otherBuildObservations: UInt64
        let current: Window
        let previous: Previous?
        let comparisons: [Comparison]

        var comparisonNotes: [Row] {
            guard let previous else { return [] }
            return comparisons.compactMap { comparison in
                let share: Fraction?
                switch comparison.metric {
                case Comparison.handoffMetric: share = current.approvals.autoHandoffs
                case Comparison.withdrawalMetric: share = current.autoWithdrawals
                default: return comparison.note
                }
                guard let share, current.approvals.auto <= current.observations,
                      comparison.perBuild <= previous.observations, comparison.fits(share) else { return nil }
                return comparison.note
            }
        }
    }

    private struct Host: Decodable {
        struct Disk: Decodable {
            let location: String
            let availableBytes, totalBytes: UInt64
        }
        let version: UInt64
        let observedAtUnixMs: UInt64?
        let vaporDataFilesystem: Disk?
    }

    private let version: UInt64
    private let host: Host?
    let development: Development

    static func read(_ data: Data) throws -> Self {
        guard data.count <= 256 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let report = try decoder.decode(Self.self, from: data)
        let dev = report.development
        guard report.version == 1, dev.retentionSecs == 604_800, dev.maxObservations == 8_192,
              dev.current.observations <= dev.maxObservations, dev.comparisons.count <= 64,
              dev.atSecs <= 253_402_300_799 else { throw CocoaError(.fileReadCorruptFile) }
        return report
    }

    var hasEvidence: Bool { development.enabled && development.current.observations > 0 }
    var disk: Row? {
        guard let host, host.version == 1, let ms = host.observedAtUnixMs, let disk = host.vaporDataFilesystem,
              let available = Int64(exactly: disk.availableBytes), disk.totalBytes > 0, disk.availableBytes <= disk.totalBytes,
              let label = ["existing_ancestor": "Vapor parent volume", "existing_directory": "Vapor disk"][disk.location],
              abs(Double(ms) / 1_000 - Double(development.atSecs)) <= 15 else { return nil }
        return Row(label, available.formatted(.byteCount(style: .file, spellsOutZero: false)) + " available")
    }

    /// Only fixed labels, scope kind, and numeric aggregates. No build string, ID, or host data.
    // spec[impl health.measurement.content]
    func draft(for target: LocalHealthContext.Target) -> String? {
        guard hasEvidence else { return nil }
        let window = development.current
        let turns = window.codexTurnTime
        let rows = window.attention + window.timing + window.details + turns
        guard !rows.isEmpty else { return nil }
        return (["Investigate these Vapor measurements and suggest one change I can verify. Ask before changing settings or routing.",
                 "\(target.label) · last 7 days · \(window.observations) \(window.observations == 1 ? "observation" : "observations") on this build"]
            + rows.map { "\($0.label) · \($0.value)" }
            + (turns.isEmpty ? [] : [CodexTurns.note])).joined(separator: "\n")
    }
}
