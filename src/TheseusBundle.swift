import Foundation

extension Bundle {
    static var module: Bundle {
        NGBundleResources() ?? Bundle.main
    }
}
