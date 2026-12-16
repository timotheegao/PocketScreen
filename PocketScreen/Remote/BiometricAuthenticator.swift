import LocalAuthentication

enum AuthenticationMethod: Equatable { case faceID, touchID, devicePasscode, unavailable }
enum AuthenticationResult: Equatable { case success, cancelled, failed, unavailable }

@MainActor
protocol BiometricAuthenticating: AnyObject {
    func method() -> AuthenticationMethod
    func authenticate(reason: String) async -> AuthenticationResult
    func cancel()
}

@MainActor
final class LocalBiometricAuthenticator: BiometricAuthenticating {
    private var context: LAContext?
    private var requestID = UUID()

    func method() -> AuthenticationMethod {
        let context = LAContext()
        defer { context.invalidate() }
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) {
            switch context.biometryType {
            case .faceID: return .faceID
            case .touchID: return .touchID
            default: break
            }
        }
        return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) ? .devicePasscode : .unavailable
    }

    func authenticate(reason: String) async -> AuthenticationResult {
        cancel()
        let request = requestID
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            context.invalidate()
            return .unavailable
        }
        self.context = context
        defer { if requestID == request { cancel() } }
        return await withTaskCancellationHandler {
            do {
                let authenticated = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
                guard !Task.isCancelled, requestID == request else { return .cancelled }
                return authenticated ? .success : .failed
            } catch let error as LAError {
                guard !Task.isCancelled, requestID == request else { return .cancelled }
                switch error.code {
                case .userCancel, .systemCancel, .appCancel, .invalidContext: return .cancelled
                case .authenticationFailed: return .failed
                default: return .unavailable
                }
            } catch { return .unavailable }
        } onCancel: {
            Task { @MainActor in
                if self.requestID == request { self.cancel() }
            }
        }
    }

    func cancel() {
        requestID = UUID()
        context?.invalidate()
        context = nil
    }
}
