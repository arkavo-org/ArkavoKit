import ArkavoCatalog
import Foundation

/// The links viewers follow into the viewer app.
public struct CreatorLinks: Sendable {
    let baseURL: URL

    /// - Parameter baseURL: The site the viewer app's universal links are on.
    public init(baseURL: URL) {
        self.baseURL = baseURL
    }

    /// The link to a creator: `sub`, then `handle` while `includesHandle` is on and `handle`, lowercased, is a handle
    /// as the identity service issues one (`CatalogField.isValidHandle`). Anything else is left out, so no other text
    /// ever stands for the creator.
    public func creatorLink(sub: String, handle: String?, includesHandle: Bool) -> URL {
        var items = [URLQueryItem(name: "sub", value: sub)]
        if includesHandle, let handle = handle?.lowercased(), CatalogField.isValidHandle(handle) {
            items.append(URLQueryItem(name: "handle", value: handle))
        }
        return link(path: "creator", items: items)
    }

    /// The link to one recording. It never carries the handle.
    public func contentLink(sub: String, contentID: String) -> URL {
        link(path: "content", items: [URLQueryItem(name: "sub", value: sub), URLQueryItem(name: "id", value: contentID)])
    }

    private func link(path: String, items: [URLQueryItem]) -> URL {
        baseURL.appending(path: path).appending(queryItems: items)
    }
}
