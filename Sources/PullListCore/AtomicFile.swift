import Foundation

extension Data {
    func writeAtomically(to url: URL) throws {
        #if os(Windows)
        // A newly written file can briefly be open without delete sharing on Windows.
        // Keep atomic replacement and surface the error if the lock persists.
        for delay in [0.02, 0.05, 0.1, 0.2] {
            do { return try write(to: url, options: .atomic) }
            catch let error as CocoaError where error.code == .fileWriteNoPermission {
                Thread.sleep(forTimeInterval: delay)
            }
        }
        #endif
        try write(to: url, options: .atomic)
    }
}
