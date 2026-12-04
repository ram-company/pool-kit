import Foundation

enum CoreMLPredictionError {

    static let asynchronousBatchPredictionFailurePrefix =
        "Unable to compute the asynchronous prediction using ML Program."

    static let backgroundExecutionNotPermittedMarker =
        "kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted"
}
