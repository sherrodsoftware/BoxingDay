import Darwin
import Foundation

nonisolated enum ExtendedAttributeError: LocalizedError {
    case couldNotRemove(attribute: String, path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .couldNotRemove(let attribute, let path, let reason):
            return """
            Boxing Day couldn't remove \(attribute) from \(path) in its copy \
            of the app, so the package was not created. \(reason)
            """
        }
    }
}

/// Removes extended attributes from Boxing Day's own working copies of apps.
nonisolated enum ExtendedAttributes {
    /// Removes `attribute` from `root` and every item inside it, without
    /// following symbolic links. An item that can't be written to is made
    /// writable just long enough to remove the attribute, then its original
    /// permissions are restored, so the packaged modes don't change. Only
    /// call this on a copy, never on the original the user chose.
    ///
    /// Returns how many items had the attribute.
    @discardableResult
    static func remove(
        _ attribute: String,
        recursivelyFrom root: URL,
        cancellation: ShellCancellation? = nil
    ) throws -> Int {
        var removedCount = 0
        try remove(attribute, at: root.path, removedCount: &removedCount)

        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else {
            return removedCount
        }
        while let relativePath = enumerator.nextObject() as? String {
            try cancellation?.throwIfCancelled()
            try remove(
                attribute,
                at: root.appendingPathComponent(relativePath).path,
                removedCount: &removedCount
            )
        }
        return removedCount
    }

    private static func remove(
        _ attribute: String,
        at path: String,
        removedCount: inout Int
    ) throws {
        if removexattr(path, attribute, XATTR_NOFOLLOW) == 0 {
            removedCount += 1
            return
        }

        let error = errno
        if error == ENOATTR {
            return
        }

        // A read-only item can't have its attributes changed until it's
        // writable. Symbolic links can't be made writable this way, and an
        // item with an immutable flag fails again below, with its reason.
        if error == EACCES || error == EPERM {
            var info = stat()
            if lstat(path, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK {
                let originalMode = info.st_mode & 0o7777
                if chmod(path, originalMode | S_IWUSR) == 0 {
                    let removed = removexattr(path, attribute, XATTR_NOFOLLOW) == 0
                    let retryError = errno
                    chmod(path, originalMode)
                    if removed {
                        removedCount += 1
                        return
                    }
                    if retryError == ENOATTR {
                        return
                    }
                    throw failure(attribute, path, retryError)
                }
            }
        }

        throw failure(attribute, path, error)
    }

    private static func failure(
        _ attribute: String,
        _ path: String,
        _ error: Int32
    ) -> ExtendedAttributeError {
        .couldNotRemove(
            attribute: attribute,
            path: path,
            reason: String(cString: strerror(error))
        )
    }
}
