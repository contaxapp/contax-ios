import AuthenticationServices
import Foundation

/// Handles Sign in with Apple results in one place.
///
/// Apple only returns the user's name and email on the *first* authorization for an app. Every
/// later sign-in (a retry, a reinstall, another device) returns just the stable user ID. So we keep
/// the name/email in the Keychain the first time and fall back to it afterwards; and a missing name
/// is never treated as a failure.
enum AppleSignIn {
    struct Profile {
        var userID: String
        var givenName: String
        var familyName: String
        var email: String
        var fullName: String { [givenName, familyName].filter { !$0.isEmpty }.joined(separator: " ") }
    }

    enum Outcome {
        /// Signed in. `profile.fullName` may be empty if Apple didn't share it and we have no cached copy.
        case signedIn(Profile)
        /// The user dismissed the sheet; not an error.
        case cancelled
        /// A real failure with a message suitable to show.
        case failed(String)
    }

    static func handle(_ result: Result<ASAuthorization, Error>) -> Outcome {
        switch result {
        case .failure(let error):
            if let auth = error as? ASAuthorizationError, auth.code == .canceled { return .cancelled }
            return .failed(message(for: error))
        case .success(let authorization):
            guard let cred = authorization.credential as? ASAuthorizationAppleIDCredential else {
                return .failed("Apple didn't return an account. Please try again.")
            }
            let id = cred.user
            var profile = Profile(userID: id,
                                  givenName: cred.fullName?.givenName ?? "",
                                  familyName: cred.fullName?.familyName ?? "",
                                  email: cred.email ?? "")
            // First authorization: remember what Apple shared. Later ones: restore it.
            if !profile.givenName.isEmpty || !profile.familyName.isEmpty || !profile.email.isEmpty {
                Keychain.save(profile.givenName, for: "apple.\(id).given")
                Keychain.save(profile.familyName, for: "apple.\(id).family")
                Keychain.save(profile.email, for: "apple.\(id).email")
            } else {
                profile.givenName = Keychain.read("apple.\(id).given") ?? ""
                profile.familyName = Keychain.read("apple.\(id).family") ?? ""
                profile.email = Keychain.read("apple.\(id).email") ?? ""
            }
            return .signedIn(profile)
        }
    }

    static func message(for error: Error) -> String {
        guard let auth = error as? ASAuthorizationError else { return error.localizedDescription }
        switch auth.code {
        case .notHandled, .failed:
            return "Sign in with Apple didn't complete. Check you're signed in to iCloud in Settings, then try again."
        case .invalidResponse:
            return "Apple sent an unexpected response. Please try again."
        case .unknown:
            return "Sign in with Apple isn't available right now. Make sure this iPhone is signed in to iCloud with two-factor authentication."
        default:
            return auth.localizedDescription
        }
    }
}
