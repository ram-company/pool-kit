import Foundation

package enum CoreMLPredictionError {

    package static let asynchronousBatchPredictionFailurePrefix =
        "Unable to compute the asynchronous prediction using ML Program."

    package static let backgroundExecutionNotPermittedMarker =
        "kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted"
}
