// Identity decision adapted from Scroll Reverser 1ddb2f52e8, Copyright 2011 Nicholas Moore, Apache-2.0.
/// A file identity captured at launch or read from the original executable path.
public struct ExecutableIdentity: Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }
}

public enum ExecutableIdentityState: Equatable, Sendable {
    case unchanged, moved, invalidated

    /// A missing launch path is a move only while the running file still exists.
    public static func evaluate(original: ExecutableIdentity, atLaunchPath: ExecutableIdentity?,
                                runningFileExists: Bool) -> Self {
        guard runningFileExists else { return .invalidated }
        guard let current = atLaunchPath else { return .moved }
        return current == original ? .unchanged : .invalidated
    }
}
