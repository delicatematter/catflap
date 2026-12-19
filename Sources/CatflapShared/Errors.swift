import Darwin
import Foundation

public struct CatflapError: Error, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
    package static func errno(_ what: String) -> CatflapError { CatflapError("\(what): \(String(cString: strerror(Darwin.errno)))") }
}

