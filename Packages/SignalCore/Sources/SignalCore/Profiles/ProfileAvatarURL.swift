// Our own profile photo's address as account records carry it (ts/util/profileAvatarUrl.preload.ts):
// 8.39 writes the full URL (`avatarUrl`) beside the path older clients use (`avatarUrlPath`,
// `profiles/<id>` on cdn0). Serein only hands it on: the photo itself comes with our profile.

enum ProfileAvatarURL {
    /// `getProfileAvatarUrlFromRecord`: the path wins unless the URL ends with it (an older
    /// client changes the path alone). Without a URL the path stands for itself.
    static func stored(url: String, path: String) -> String? {
        guard !path.isEmpty else { return nil }
        return url == path || url.hasSuffix("/" + path) ? url : path
    }

    /// `getProfileAvatarPath`, and the URL when we know it.
    static func record(_ stored: String?) -> (url: String?, path: String) {
        guard let stored else { return (nil, "") }
        guard stored.hasPrefix("https://") || stored.hasPrefix("http://") else { return (nil, stored) }
        let parts = stored.split(separator: "/", maxSplits: 3)      // "https:", host, "profiles", id…
        guard parts.count == 4, parts[2] == "profiles" else { return (stored, stored) }
        return (stored, "profiles/" + parts[3])
    }
}
