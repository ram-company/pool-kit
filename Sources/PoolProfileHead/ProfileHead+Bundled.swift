internal import Foundation

extension ProfileHead {
    /// The scorers this package ships, for SigLIP 2 and the current catalog: trained on public images with a
    /// teacher model's labels and measured against search before each signal was let in. Read once from the
    /// package's resources; nothing is downloaded. Nil only if the resource does not read.
    public static let bundled: ProfileHead? = {
        guard let url = Bundle.module.url(forResource: "profile-head", withExtension: "json"), let json = try? Data(contentsOf: url) else { return nil }
        return try? ProfileHead(json: json)
    }()
}
