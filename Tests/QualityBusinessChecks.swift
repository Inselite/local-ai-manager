import Foundation

/// Pure fixtures: no model, server, clock, files, subprocesses or external data.
enum QualityBusinessChecks {
    static let invoice = #"{"invoice_number":"F-2026-0318","invoice_date":"2026-11-18","due_date":"2026-12-02","supplier":"Noorderlicht Werkplek BV","customer":"Studio Riet BV","purchase_order":"INK-7702","currency":"EUR","credit_note":false,"lines":[{"sku":"MON-27","quantity":3,"unit_net_cents":18950,"line_net_cents":56850},{"sku":"ARM-D","quantity":2,"unit_net_cents":4250,"line_net_cents":8500}],"net_cents":65350,"vat_cents":13724,"total_cents":79074,"paid_cents":20000,"balance_cents":59074}"#
    static let document = #"{"document_id":"BES-2026-44","meeting_date":"2026-11-23","project":"Magazijn Noord","approved":true,"budget_net_cents":1840000,"reserve_net_cents":160000,"go_live_date":"2027-01-18","contract_signed":false,"supplier":"Delta Stellingen BV","cancellation_deadline":null,"actions":[{"id":"A1","owner":"Sanne Vos","due_date":"2026-11-30","done":false},{"id":"A2","owner":"Omar Bakker","due_date":"2026-12-04","done":true}]}"#
    static let agent = #"{"quote_id":"Q-842-7","customer_id":"C-204","sku":"DOCK-USB4","quantity":7,"currency":"EUR","net_cents":80250,"vat_cents":16853,"total_cents":97103,"requires_approval":false}"#

    static func run() throws {
        try extraction()
        try toolValidation()
        print("PASS: business extraction ground truth, strict JSON types, bounded native tool dispatch and local quote arithmetic")
    }

    private static func check(_ condition: @autoclosure () throws -> Bool) throws {
        guard try condition() else { throw RuntimeError("Business quality regression failed.") }
    }

    private static func json(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private static func verdict(_ text: String, _ expected: QualityBusiness.Expected, finish: String = "stop",
                                calls: [[String: Any]] = []) -> QualityVerdict {
        QualityBusiness.validate(QualityReply(text: text, finish: finish, calls: calls), expected: expected)
    }

    private static func extraction() throws {
        let invoiceExpected = QualityBusiness.invoiceExpected
        let documentExpected = QualityBusiness.documentExpected
        let agentExpected = QualityBusiness.agentExpected
        let good = verdict(invoice, invoiceExpected)
        try check(good.outcome == .passed && good.passed == 21 && good.total == 21)
        let goodDocument = verdict(document, documentExpected)
        try check(goodDocument.outcome == .passed && goodDocument.passed == 18 && goodDocument.total == 18)
        let goodAgent = verdict(agent, agentExpected)
        try check(goodAgent.outcome == .passed && goodAgent.passed == 9 && goodAgent.total == 9)
        guard let original = QualityBusiness.object(invoice), let documentObject = QualityBusiness.object(document) else {
            throw RuntimeError("Business quality fixture is malformed.")
        }
        // Dictionary order and whitespace must not affect extraction.
        try check(verdict(try json(original), invoiceExpected).outcome == .passed)
        for malformed in ["", "{} trailing", "[]", "null", "```json\n\(invoice)\n```", String(invoice.dropLast())] {
            try check(verdict(malformed, invoiceExpected).outcome == .invalidFormat)
        }
        for finish in ["length", "max_tokens"] {
            let stopped = verdict(invoice, invoiceExpected, finish: finish)
            try check(stopped.outcome == .tokenLimit && stopped.passed == 0)
        }
        try check(verdict(invoice, invoiceExpected, finish: "content_filter").outcome == .invalidFormat)
        try check(verdict(invoice, invoiceExpected, calls: [["id": "unexpected"]]).outcome == .toolMismatch)
        var wrong = original
        wrong["total_cents"] = 82000 // distractor quote, not the invoice total
        let semantic = verdict(try json(wrong), invoiceExpected)
        try check(semantic.outcome == .wrongAnswer && semantic.passed == 20 && semantic.total == 21)
        wrong = original
        wrong["purchase_order"] = nil
        try check(verdict(try json(wrong), invoiceExpected).outcome == .invalidFormat)
        wrong = original
        wrong["total"] = wrong.removeValue(forKey: "total_cents")
        try check(verdict(try json(wrong), invoiceExpected).outcome == .invalidFormat)
        wrong = original
        wrong["extra"] = "ignored?"
        try check(verdict(try json(wrong), invoiceExpected).outcome == .invalidFormat)
        for badNumber in [true, "79074", 79074.25, NSNull(), [79074]] as [Any] {
            wrong = original
            wrong["total_cents"] = badNumber
            try check(verdict(try json(wrong), invoiceExpected).outcome == .invalidFormat)
        }
        for badBoolean in [0, "false", NSNull()] as [Any] {
            wrong = original
            wrong["credit_note"] = badBoolean
            try check(verdict(try json(wrong), invoiceExpected).outcome == .invalidFormat)
        }
        wrong = original
        wrong["supplier"] = 42
        try check(verdict(try json(wrong), invoiceExpected).outcome == .invalidFormat)
        var badLines = original["lines"] as! [[String: Any]]
        badLines[0]["quantity"] = true
        wrong = original
        wrong["lines"] = badLines
        try check(verdict(try json(wrong), invoiceExpected).outcome == .invalidFormat)
        badLines = original["lines"] as! [[String: Any]]
        badLines[1]["unit_net_cents"] = nil
        wrong["lines"] = badLines
        try check(verdict(try json(wrong), invoiceExpected).outcome == .invalidFormat)
        wrong["lines"] = []
        try check(verdict(try json(wrong), invoiceExpected).outcome == .invalidFormat)
        var badDocument = documentObject
        badDocument["budget_net_cents"] = 2100000
        badDocument["contract_signed"] = true
        badDocument["supplier"] = "Noordrek BV"
        let distractors = verdict(try json(badDocument), documentExpected)
        try check(distractors.outcome == .wrongAnswer && distractors.passed == 15)
        badDocument = documentObject
        badDocument["cancellation_deadline"] = "2026-12-07"
        try check(verdict(try json(badDocument), documentExpected).outcome == .wrongAnswer)
        badDocument["cancellation_deadline"] = false
        try check(verdict(try json(badDocument), documentExpected).outcome == .invalidFormat)
        badDocument = documentObject
        badDocument["actions"] = Array((documentObject["actions"] as! [[String: Any]]).reversed())
        try check(verdict(try json(badDocument), documentExpected).outcome == .wrongAnswer)
        try check(QualityBusiness.integer(NSNumber(value: true)) == nil)
        try check(QualityBusiness.integer(NSNumber(value: 7.5)) == nil)
        try check(QualityBusiness.integer("7") == nil)
        try check(QualityBusiness.integer(NSNumber(value: Double.infinity)) == nil)
        try check(QualityBusiness.integer(NSNumber(value: UInt64.max)) == nil)
        try check(QualityBusiness.integer(NSNumber(value: 7.0)) == 7)
    }

    private static func call(_ name: String, _ args: [String: Any], id: String = "call_1") throws -> [String: Any] {
        ["id": id, "type": "function", "function": ["name": name, "arguments": try json(args)]]
    }

    private static func reply(_ call: [String: Any], finish: String = "tool_calls") -> QualityReply {
        QualityReply(text: "", finish: finish, calls: [call])
    }

    private static func denied(_ reply: QualityReply, afterLookup: Bool = false,
                               length: Bool = false) throws {
        var run = QualityBusiness.AgentRun()
        if afterLookup {
            _ = try run.accept(self.reply(try call("lookup_offer", ["customer_id": "C-204", "sku": "DOCK-USB4"])))
        }
        do {
            _ = try run.accept(reply)
        } catch QualityBusiness.ToolFailure.mismatch {
            try check(!length && run.step == (afterLookup ? 1 : 0))
            return
        } catch QualityBusiness.ToolFailure.length {
            try check(length && run.step == (afterLookup ? 1 : 0))
            return
        }
        throw RuntimeError("Business dispatcher admitted an invalid tool call.")
    }

    private static func toolValidation() throws {
        let lookup = try call("lookup_offer", ["customer_id": "C-204", "sku": "DOCK-USB4"])
        let calculate = try call("calculate_quote", ["offer_ref": "OF-842", "quantity": 7], id: "call_2")
        var run = QualityBusiness.AgentRun()
        let first = try run.accept(reply(lookup))
        try check(run.step == 1 && run.ids == ["call_1"])
        try check(first[1]["role"] as? String == "tool" && first[1]["tool_call_id"] as? String == "call_1")
        guard let lookupText = first[1]["content"] as? String, let found = QualityBusiness.object(lookupText) else {
            throw RuntimeError("Business lookup result is malformed.")
        }
        try check(found["offer_ref"] as? String == "OF-842" && QualityBusiness.integer(found["unit_net_cents"]!) == 12500)
        let second = try run.accept(reply(calculate))
        try check(run.step == 2 && run.ids == ["call_1", "call_2"])
        try check(second[1]["tool_call_id"] as? String == "call_2")
        let exactQuote: QualityBusiness.Expected = .object([
            "quote_id": .string("Q-842-7"), "customer_id": .string("C-204"), "sku": .string("DOCK-USB4"),
            "quantity": .integer(7), "currency": .string("EUR"), "subtotal_cents": .integer(87500),
            "discount_cents": .integer(8750), "shipping_cents": .integer(1500), "net_cents": .integer(80250),
            "vat_cents": .integer(16853), "total_cents": .integer(97103), "requires_approval": .boolean(false)
        ])
        guard let quoteText = second[1]["content"] as? String else { throw RuntimeError("Missing local quote result.") }
        try check(verdict(quoteText, exactQuote).outcome == .passed)
        do {
            _ = try run.accept(reply(try call("lookup_offer", ["customer_id": "C-204", "sku": "DOCK-USB4"], id: "call_3")))
            throw RuntimeError("Business dispatcher exceeded its step bound.")
        } catch QualityBusiness.ToolFailure.mismatch { }
        try denied(reply(calculate)) // valid tool, wrong order
        try denied(reply(lookup), afterLookup: true) // repeated lookup / reused ID
        try denied(reply(try call("calculate_quote", ["offer_ref": "OF-842", "quantity": 7])), afterLookup: true) // duplicate ID
        try denied(reply(try call("execute_command", ["command": "noop"])))
        try denied(QualityReply(text: "", finish: "tool_calls", calls: [lookup, calculate]))
        try denied(QualityReply(text: "already done", finish: "stop", calls: []))
        try denied(reply(lookup, finish: "stop"))
        try denied(reply(lookup, finish: "length"), length: true)
        try denied(reply(calculate, finish: "length"), afterLookup: true, length: true)
        for args in [
            ["customer_id": "C-999", "sku": "DOCK-USB4"], ["customer_id": "C-204", "sku": "OTHER"],
            ["customer_id": true, "sku": "DOCK-USB4"], ["customer_id": "C-204"],
            ["customer_id": "C-204", "sku": "DOCK-USB4", "quantity": 7]
        ] as [[String: Any]] { try denied(reply(try call("lookup_offer", args))) }
        for args in [
            ["offer_ref": "OF-999", "quantity": 7], ["offer_ref": "OF-842", "quantity": 70],
            ["offer_ref": "OF-842", "quantity": 6], ["offer_ref": "OF-842", "quantity": true],
            ["offer_ref": "OF-842", "quantity": "7"], ["offer_ref": "OF-842", "quantity": 7.25],
            ["offer_ref": "OF-842"], ["offer_ref": "OF-842", "quantity": 7, "approved": true]
        ] as [[String: Any]] { try denied(reply(try call("calculate_quote", args, id: "call_2")), afterLookup: true) }
        for id in ["", "call 1", "call/1", "é", String(repeating: "a", count: 97)] {
            try denied(reply(try call("lookup_offer", ["customer_id": "C-204", "sku": "DOCK-USB4"], id: id)))
        }
        var malformed = lookup
        malformed["id"] = 1
        try denied(reply(malformed))
        malformed = lookup
        malformed["type"] = "custom"
        try denied(reply(malformed))
        malformed = lookup
        malformed["tool_call_id"] = malformed.removeValue(forKey: "id")
        try denied(reply(malformed))
        malformed = lookup
        malformed["function"] = ["name": "lookup_offer", "arguments": "{broken"]
        try denied(reply(malformed))
        malformed["function"] = ["name": "lookup_offer", "arguments": ["customer_id": "C-204", "sku": "DOCK-USB4"]]
        try denied(reply(malformed))
        malformed["function"] = ["name": "lookup_offer", "arguments": "{}", "extra": true]
        try denied(reply(malformed))
        guard let offer = QualityBusiness.lookupOffer(customerID: "C-204", sku: "DOCK-USB4") else {
            throw RuntimeError("Missing local catalogue fixture.")
        }
        try check(QualityBusiness.lookupOffer(customerID: "C-999", sku: "DOCK-USB4") == nil)
        try check(QualityBusiness.calculateQuote(offer, quantity: 0) == nil)
        try check(QualityBusiness.calculateQuote(offer, quantity: 21) == nil)
        let freeShipping = QualityBusiness.calculateQuote(offer, quantity: 9)!
        try check(QualityBusiness.integer(freeShipping["shipping_cents"]!) == 0)
        try check(QualityBusiness.integer(freeShipping["total_cents"]!) == 122513)
        let approval = QualityBusiness.calculateQuote(offer, quantity: 12)!
        try check((approval["requires_approval"] as? Bool) == true && QualityBusiness.integer(approval["total_cents"]!) == 163350)
        let forged = QualityBusiness.Offer(reference: "OF-842", unitCents: .max, discountPercent: 10,
                                          shippingCents: 1500, freeShippingAtCents: 100000, vatPercent: 21)
        try check(QualityBusiness.calculateQuote(forged, quantity: 7) == nil)
    }
}
