import Foundation
import Metal

package extension Error {

    var indicatesBackgroundGPUDenial: Bool {
        var stack: [any Error] = [self]
        while let error = stack.popLast() {
            let nsError = error as NSError
            if nsError.domain == MTLCommandBufferErrorDomain,
               nsError.code == MTLCommandBufferError.Code.notPermitted.rawValue {
                return true
            }
            if nsError.localizedDescription.contains(
                CoreMLPredictionError.backgroundExecutionNotPermittedMarker
            ) {
                return true
            }
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
                stack.append(underlying)
            }
            stack.append(contentsOf: nsError.underlyingErrors)
        }
        return false
    }
}
