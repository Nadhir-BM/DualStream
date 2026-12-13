import SwiftUI

/// macOS 13 equivalents of SwiftUI features that came with macOS 14.
extension View {
    @ViewBuilder
    func onValueChange<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(macOS 14.0, *) {
            onChange(of: value) { _, newValue in action(newValue) }
        } else {
            onChange(of: value, perform: action)
        }
    }

    /// On macOS 13 the row stays selectable; every option here also falls back when it is not supported.
    @ViewBuilder
    func selectionDisabledIfSupported(_ disabled: Bool) -> some View {
        if #available(macOS 14.0, *) {
            selectionDisabled(disabled)
        } else {
            self
        }
    }
}

extension Path {
    func merged(with other: Path) -> Path {
        if #available(macOS 14.0, *) { return union(other) }
        return Path(cgPath.union(other.cgPath))
    }
}
