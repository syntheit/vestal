import Foundation

// MARK: - vestal login-item
//
// `vestal login-item on|off|status`: whether vestal starts at login. The
// macOS app carries it out with SMAppService (VestalMac/LoginItem.swift).

public enum LoginItemCommand {
    public enum Action: String, Equatable, Sendable {
        case on, off, status
    }
}
