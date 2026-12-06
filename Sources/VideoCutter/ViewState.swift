import SwiftUI

/// The macOS 27 SDK declares `@State` as a macro whose plugin ships only with Xcode, so it fails to
/// expand with the Command Line Tools. This alias refers to the `State` property wrapper itself.
typealias ViewState = SwiftUI.State
