import Foundation
import PoolKit

/// Where the app gives PoolKit a face model. PoolKit ships none, so this is nil and the screen shows no
/// people. To read faces, return a setup here: `.openModel("sface", in: directory)` for an open model
/// already installed in `directory`, or the setup a face model's adapter package gives.
enum FaceModel {
    static func setup(in directory: URL) -> FaceSetup? {
        nil
    }
}
