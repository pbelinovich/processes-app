import Foundation
import Security

// Secrets from the login Keychain: a task stores only the item's service and account. The value is read
// at launch preparation, passed to the child's environment and never written to disk, logs, state,
// history, previews, CLI output or error messages.

/// A generic-password Keychain item (`security add-generic-password -s <service> -a <account> -w`).
struct KeychainRef: Codable, Equatable, Sendable {
    var service: String
    var account: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.service.hasSameUTF8(as: rhs.service) && lhs.account.hasSameUTF8(as: rhs.account)
    }

    var label: String { "\(service)/\(account)" }
    var containsNUL: Bool { service.containsNUL || account.containsNUL }
}

extension Dictionary where Key == String, Value == KeychainRef {
    func hasSameUTF8(as other: Self) -> Bool {
        count == other.count && allSatisfy { key, value in
            guard let index = other.index(forKey: key) else { return false }
            let entry = other[index]
            return key.hasSameUTF8(as: entry.key) && value == entry.value
        }
    }
}

enum TaskSecretError: Error, Equatable, Sendable {
    case notFound
    case denied
    case notText
    case status(Int32)
}

protocol TaskSecretStore: Sendable {
    /// The item's data. May block while macOS asks the user to allow access.
    func read(_ ref: KeychainRef) throws -> Data
}

struct LiveKeychainSecrets: TaskSecretStore {
    func read(_ ref: KeychainRef) throws -> Data {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: ref.service,
            kSecAttrAccount: ref.account,
            kSecMatchLimit: kSecMatchLimitOne,
            kSecReturnData: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw TaskSecretError.notText }
            return data
        case errSecItemNotFound: throw TaskSecretError.notFound
        case errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed: throw TaskSecretError.denied
        default: throw TaskSecretError.status(status)
        }
    }
}

enum TaskKeychain {
    /// Reads every referenced item. A failure names the variable and the item, never a value.
    static func resolve(_ references: [String: KeychainRef], from store: any TaskSecretStore) throws -> [String: String] {
        var values: [String: String] = [:]
        for (name, ref) in references.sorted(by: { $0.key < $1.key }) {
            let reason: String
            do {
                let data = try store.read(ref)
                if let text = String(data: data, encoding: .utf8), !text.containsNUL {
                    values[name] = text
                    continue
                }
                reason = "the item is not text"
            } catch {
                switch error as? TaskSecretError {
                case .notFound: reason = "no such generic password item"
                case .denied: reason = "access was denied"
                case .notText: reason = "the item is not text"
                case .status(let code): reason = "Keychain error \(code)"
                case nil: reason = "the item could not be read"
                }
            }
            throw LaunchFailure(message: "Could not read \(name) from Keychain (service “\(ref.service)”, account “\(ref.account)”): \(reason).")
        }
        return values
    }

    // MARK: Validation

    static func isVariableName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || (first.isASCII && first.properties.isAlphabetic) else { return false }
        return name.unicodeScalars.allSatisfy { $0 == "_" || ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) }
    }

    static func validationErrors(_ references: [String: KeychainRef], environment: [String: String]) -> [String] {
        var errors: [String] = []
        for (name, ref) in references.sorted(by: { $0.key < $1.key }) {
            if !isVariableName(name) {
                errors.append("Invalid Keychain variable name: \(name). Use letters, digits and _.")
            } else if name == "PATH" || name == LaunchRequest.markerKey {
                errors.append("\(name) cannot come from Keychain.")
            } else if environment[name] != nil {
                errors.append("\(name) is set both in Environment and from Keychain; keep one.")
            }
            let fields = [ref.service, ref.account]
            if fields.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                errors.append("Enter both a Keychain service and an account for \(name).")
            } else if fields.contains(where: { $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }) {
                errors.append("The Keychain service and account for \(name) must be on one line.")
            } else if ref.account.contains("/") {
                errors.append("The Keychain account for \(name) must not contain /.")
            }
        }
        return errors
    }

    // MARK: Editor text: one NAME=service/account per line

    /// The account is the text after the last `/`, so a service may contain `/` but an account may not.
    /// A line without `/` keeps an empty account, which validation reports.
    static func parseEditorLines(_ text: String) -> [String: KeychainRef] {
        var result: [String: KeychainRef] = [:]
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").split(separator: "\n")
        for line in lines where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            let item = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            if let slash = item.lastIndex(of: "/") {
                result[name] = KeychainRef(service: item[..<slash].trimmingCharacters(in: .whitespaces),
                                           account: item[item.index(after: slash)...].trimmingCharacters(in: .whitespaces))
            } else {
                result[name] = KeychainRef(service: item, account: "")
            }
        }
        return result
    }

    static func editorText(_ references: [String: KeychainRef]) -> String {
        references.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.label)" }.joined(separator: "\n")
    }

    /// For “Will run”: references only, never values.
    static func previewLines(_ references: [String: KeychainRef]) -> [String] {
        references.sorted { $0.key < $1.key }.map { "\($0.key)=‹Keychain: \($0.value.label)›" }
    }
}

extension TaskDefinition {
    /// The power and Keychain fields, compared by bytes like the rest of the definition.
    func hasSamePowerAndSecrets(as other: Self) -> Bool {
        keepAwake == other.keepAwake && onlyOnACPower == other.onlyOnACPower &&
            keychainEnvironment.hasSameUTF8(as: other.keychainEnvironment)
    }
}
