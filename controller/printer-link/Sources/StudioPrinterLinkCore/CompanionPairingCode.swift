enum CompanionPairingCode {
    static func display(_ code: String) -> String? {
        guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return String(code.prefix(3)) + " " + String(code.suffix(3))
    }
}
