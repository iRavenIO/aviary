import AviaryAppCore
import SwiftUI

extension EnvironmentValues {
    /// The keys a policy closes. The root view sets it from the app model.
    @Entry var closedKeys = ClosedKeys()
}

extension View {
    /// Nothing at all where a policy closed it: no control, not even a dimmed one.
    @ViewBuilder func removed(_ closed: Bool) -> some View {
        if !closed { self }
    }
}
