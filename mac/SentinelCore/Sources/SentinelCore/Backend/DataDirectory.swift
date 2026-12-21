import Darwin
import Foundation

public enum DataDirectoryError: Error, Equatable, Sendable {
    case symlink(path: String)
    case forbiddenLocation(path: String)
    case wrongOwner(path: String, ownerUID: uid_t, expectedUID: uid_t)
    case ioError(path: String, message: String)
}

public enum DataDirectory {
    private static let forbiddenRelativeDirectories = [
        "Documents",
        "Desktop",
        "Downloads",
        "Library/Mobile Documents",
    ]

    @discardableResult
    public static func prepare(
        at url: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        expectedUID: uid_t = getuid()
    ) throws(DataDirectoryError) -> URL {
        let path = url.path

        var st = stat()
        let statResult = lstat(path, &st)
        if statResult == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw .symlink(path: path)
            }
            try rejectIfForbidden(url: url, homeDirectory: homeDirectory)
            if (st.st_mode & S_IFMT) != S_IFDIR {
                throw .ioError(path: path, message: "Path exists and is not a directory")
            }
            if st.st_uid != expectedUID {
                throw .wrongOwner(path: path, ownerUID: st.st_uid, expectedUID: expectedUID)
            }
            if (st.st_mode & 0o777) != 0o700 {
                guard chmod(path, 0o700) == 0 else {
                    throw .ioError(path: path, message: String(cString: strerror(errno)))
                }
            }
            return url
        }

        let err = errno
        if err != ENOENT {
            throw .ioError(path: path, message: String(cString: strerror(err)))
        }

        try rejectIfForbidden(url: url, homeDirectory: homeDirectory)

        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        } catch {
            throw .ioError(path: path, message: error.localizedDescription)
        }

        // Explicitly apply 0o700 in case process umask masked any bits.
        guard chmod(path, 0o700) == 0 else {
            throw .ioError(path: path, message: String(cString: strerror(errno)))
        }

        return url
    }

    private static func rejectIfForbidden(url: URL, homeDirectory: URL) throws(DataDirectoryError) {
        let candidate = normalizedPath(url)
        let home = normalizedPath(homeDirectory)

        for relative in forbiddenRelativeDirectories {
            let prefix = normalizedPath(URL(fileURLWithPath: home).appendingPathComponent(relative, isDirectory: true))
            if candidate == prefix || candidate.hasPrefix(prefix + "/") {
                throw .forbiddenLocation(path: url.path)
            }
        }
    }

    private static func normalizedPath(_ url: URL) -> String {
        let standardized = url.standardizedFileURL.path
        if standardized.count > 1 && standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }
}
