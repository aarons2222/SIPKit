/// The app retains its CallKit delegate, PushKit correlation and recovery policies.
public enum SIPKitCallKitAvailability {
    public static var supported: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }
}
