import Darwin
import Foundation

/// Only the local, signed desktop UI can acknowledge a detached operation.
/// The host owns eligibility and challenge lifetime. No grant, credential,
/// print data or command is moved to another device.
struct CompanionLocalRecovery: Decodable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        let printer_id: String
        let printer_name: String
        let printer_host: String
        let operation_id: String
        let kind: String
        let state: String
        let challenge: String

        var valid: Bool {
            guard CompanionSetupContext.isSHA(printer_id), printer_id.utf8.count == 64,
                  StudioPairingV3.validName(printer_name), StudioPairingV3.privateIPv4(printer_host),
                  UUID(uuidString: operation_id)?.uuidString.lowercased() == operation_id,
                  CompanionLocalRecovery.uuid4(challenge) else { return false }
            return kind == "print" ? ["uncertain", "attention", "unconfirmed"].contains(state)
                : kind == "storage" && state == "uncertain"
        }

        var title: String {
            printer_name + " · " + printer_host + " · " + (kind == "print" ? "Print " : "File ") + operation_id.prefix(8)
        }
    }

    let schema_version: Int
    let scope: String
    let session_id: String
    let updated_at: TimeInterval
    let operations: [Item]
    let pending_blocked_printers: [String]
    let resolved_challenge: String?

    private static func uuid4(_ value: String) -> Bool {
        guard let id = UUID(uuidString: value), id.uuidString.lowercased() == value else { return false }
        return (id.uuid.6 >> 4) == 4 && (id.uuid.8 >> 6) == 2
    }

    static func read(directory: URL, scope: String, session: String, now: Date) -> Self? {
        let path = directory.appendingPathComponent("print-recovery.json")
        guard let bytes = try? CompanionSetupFiles.read(path.path, maximum: 262144),
              let value = try? JSONDecoder().decode(Self.self, from: bytes),
              value.schema_version == 1, value.scope == scope, CompanionSetupContext.isSHA(scope),
              value.session_id == session, uuid4(session),
              (0..<30).contains(now.timeIntervalSince1970 - value.updated_at),
              value.operations.allSatisfy(\.valid),
              Set(value.operations.map(\.challenge)).count == value.operations.count,
              value.pending_blocked_printers.allSatisfy(CompanionSetupContext.isSHA),
              value.resolved_challenge.map(uuid4) != false else { return nil }
        return value
    }

    private struct Request: Encodable {
        let schema_version = 1
        let scope: String
        let session_id: String
        let operation: Item
        let checked = true
    }

    func submitChecked(_ item: Item, in directory: URL) throws {
        guard operations.contains(item), resolved_challenge != item.challenge else {
            throw CompanionSetupError.changedInstallation
        }
        let temporary = directory.appendingPathComponent(".print-recovery-" + UUID().uuidString)
        let target = directory.appendingPathComponent("print-recovery-request.json")
        let data = try JSONEncoder().encode(Request(scope: scope, session_id: session_id, operation: item))
        defer { _ = unlink(temporary.path) }
        try CompanionSetupFiles.writeNew(data, to: temporary)
        // Never overwrite another pending owner confirmation.
        guard renamex_np(temporary.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw CompanionSetupError.writeUnavailable
        }
    }

    func confirms(_ item: Item, after previous: Self) -> Bool {
        scope == previous.scope && session_id == previous.session_id && updated_at >= previous.updated_at
            && resolved_challenge == item.challenge && !operations.contains { $0.operation_id == item.operation_id }
    }
}

extension CompanionSetupEnvironment {
    func acknowledgeDetached(_ item: CompanionLocalRecovery.Item) async -> Bool { false }
    func permitsPromotion(_ printer: CompanionPrinter) async -> Bool { true }
}
