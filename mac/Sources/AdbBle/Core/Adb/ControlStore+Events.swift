import AdbBleControl
import Foundation

extension ControlStore {
    @MainActor
    func executeControlEvent(_ request: ControlRequest) async -> ControlResponse {
        switch request.method {
        case "event.schema":
            return .success(id: request.id, method: request.method, result: EventBridgeContract.schemaJSON())

        case "event.config.get":
            return .success(id: request.id, method: request.method, result: events.configSummaryJSON())

        case "event.config.set":
            return executeEventConfigSet(request)

        case "event.token":
            return executeEventToken(request)

        case "event.snippet":
            return executeEventSnippet(request)

        case "event.emit":
            return executeEventEmit(request)

        case "event.test":
            let payload = "{\"source\":\"mac\",\"ts\":\(Int(Date().timeIntervalSince1970))}"
            events.emitToPhone(topic: "event.test", payload: payload)
            return .success(id: request.id, method: request.method, result: [
                "sent": .bool(true),
                "topic": .string("event.test"),
                "enabled": .bool(events.enabled)
            ])

        case "event.sub":
            return executeEventSub(request)

        case "event.unsub":
            let id = request.params["id"]?.stringValue ?? ""
            let removed = events.removeRule(id: id)
            return .success(id: request.id, method: request.method, result: [
                "removed": .bool(removed),
                "id": .string(id)
            ])

        case "event.ls":
            let ruleValues = events.rules.map(ruleJSON)
            var result: [String: JSONValue] = [
                "count": .int(ruleValues.count),
                "rules": .array(ruleValues)
            ]
            if let lastIn = events.lastIn { result["lastIn"] = lastIn.jsonValue }
            if let lastOut = events.lastOut { result["lastOut"] = lastOut.jsonValue }
            return .success(id: request.id, method: request.method, result: result)

        case "event.watch":
            let since = request.params["since"]?.intValue ?? 0
            let glob = request.params["glob"]?.stringValue
            let matched = events.events(since: since, glob: glob)
            let lastSeq = matched.last?.seq ?? events.history.last?.seq ?? since
            return .success(id: request.id, method: request.method, result: [
                "count": .int(matched.count),
                "lastSeq": .int(lastSeq),
                "events": .array(matched.map(\.jsonValue))
            ])

        default:
            return .failure(id: request.id, method: request.method, code: "unknown_method",
                            message: "Unknown method '\(request.method)'", exitCode: 1)
        }
    }

    @MainActor
    private func executeEventConfigSet(_ request: ControlRequest) -> ControlResponse {
        let enabled = request.params["enabled"]?.boolValue
        let targetPkg = request.params["targetPkg"]?.stringValue
        if let targetPkg, !targetPkg.isEmpty, !EventBridgeContract.isValidPackageName(targetPkg) {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Invalid Android package name '\(targetPkg)'", exitCode: 1, retryable: false)
        }
        events.updateConfig(enabled: enabled, targetPkg: targetPkg)
        return .success(id: request.id, method: request.method, result: events.configSummaryJSON())
    }

    @MainActor
    private func executeEventToken(_ request: ControlRequest) -> ControlResponse {
        let rotate = request.params["rotate"]?.boolValue ?? false
        if rotate && !request.confirm {
            return .failure(id: request.id, method: request.method, code: "confirmation_required",
                            message: "'event.token --rotate' invalidates existing callers — retry with --yes to confirm",
                            exitCode: 1, retryable: false)
        }
        let value = rotate ? events.rotateToken() : events.currentToken(createIfMissing: true)
        return .success(id: request.id, method: request.method, result: [
            "token": .string(value),
            "rotated": .bool(rotate)
        ])
    }

    @MainActor
    private func executeEventSnippet(_ request: ControlRequest) -> ControlResponse {
        let topic = request.params["topic"]?.stringValue ?? "example.ping"
        guard EventBridgeContract.isValidTopic(topic) else {
            return .failure(id: request.id, method: request.method, code: "invalid_topic",
                            message: "Invalid topic '\(topic)'", exitCode: 1, retryable: false)
        }
        let payload = request.params["payload"]?.stringValue
        let cmd = EventBridgeContract.amBroadcastSnippet(
            token: events.currentToken(createIfMissing: true),
            topic: topic,
            payload: payload
        )
        return .success(id: request.id, method: request.method, result: [
            "command": .string(cmd),
            "action": .string(EventBridgeContract.actionEmit),
            "package": .string(EventBridgeContract.packageName),
            "topic": .string(topic)
        ])
    }

    @MainActor
    private func executeEventEmit(_ request: ControlRequest) -> ControlResponse {
        guard events.enabled else {
            return .failure(id: request.id, method: request.method, code: "event_disabled",
                            message: "Event bridge is disabled — run 'adbble event config set --enabled true'",
                            exitCode: 1, retryable: false)
        }
        let topic = request.params["topic"]?.stringValue ?? ""
        guard EventBridgeContract.isValidTopic(topic) else {
            return .failure(id: request.id, method: request.method, code: "invalid_topic",
                            message: "Invalid topic '\(topic)' (expected \(EventBridgeContract.topicPattern))",
                            exitCode: 1, retryable: false)
        }
        let payload = request.params["payload"]?.stringValue
        if let payload, payload.utf8.count > EventBridgeContract.maxPayloadBytes {
            return .failure(id: request.id, method: request.method, code: "invalid_payload",
                            message: "Payload exceeds \(EventBridgeContract.maxPayloadBytes) bytes",
                            exitCode: 1, retryable: false)
        }
        events.emitToPhone(topic: topic, payload: payload)
        return .success(id: request.id, method: request.method, result: [
            "sent": .bool(true),
            "topic": .string(topic)
        ])
    }

    private func executeEventSub(_ request: ControlRequest) -> ControlResponse {
        let glob = request.params["glob"]?.stringValue ?? ""
        guard EventBridgeContract.isValidGlob(glob) else {
            return .failure(id: request.id, method: request.method, code: "invalid_topic",
                            message: "Invalid glob '\(glob)'", exitCode: 1, retryable: false)
        }
        let action = request.params["action"]?.stringValue
        let exec = request.params["exec"]?.arrayValue?.compactMap(\.stringValue)
        guard action != nil || (exec?.isEmpty == false) else {
            return .failure(id: request.id, method: request.method, code: "invalid_params",
                            message: "Specify --action <method> or --exec <cmd>", exitCode: 1, retryable: false)
        }
        let id = request.params["id"]?.stringValue ?? String(UUID().uuidString.prefix(8).lowercased())
        let rule = EventRule(
            id: id,
            glob: glob,
            action: action,
            ttlSeconds: request.params["ttl"]?.intValue,
            exec: exec,
            onExpireAction: request.params["onExpireAction"]?.stringValue,
            onExpireExec: request.params["onExpireExec"]?.arrayValue?.compactMap(\.stringValue)
        )
        events.addRule(rule)
        return .success(id: request.id, method: request.method, result: ["rule": ruleJSON(rule)])
    }

    /// Runs an allowlisted in-process `ControlServer` action from an event rule without spawning a subprocess.
    @MainActor
    func runBuiltinEventAction(_ action: String) {
        guard EventBridgeContract.builtinActions.contains(action) else {
            appendLog("event · ignored non-allowlisted action '\(action)'")
            return
        }
        let request = ControlRequest(
            id: "event-\(UUID().uuidString.prefix(8))",
            method: action,
            confirm: true
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            let descriptor = ControlCommandSchema.descriptor(for: action)
            _ = await self.executeControlRequest(request, descriptor: descriptor)
        }
    }

    private func ruleJSON(_ rule: EventRule) -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(rule.id),
            "glob": .string(rule.glob)
        ]
        if let action = rule.action { obj["action"] = .string(action) }
        if let ttl = rule.ttlSeconds { obj["ttl"] = .int(ttl) }
        if let exec = rule.exec { obj["exec"] = .array(exec.map(JSONValue.string)) }
        if let onExpireAction = rule.onExpireAction { obj["onExpireAction"] = .string(onExpireAction) }
        if let onExpireExec = rule.onExpireExec { obj["onExpireExec"] = .array(onExpireExec.map(JSONValue.string)) }
        return .object(obj)
    }
}
