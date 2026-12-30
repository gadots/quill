/// quill's version, shown by `quill --version`.
///
/// Source builds say "dev". The release workflow
/// (`.github/workflows/release.yml`) replaces the string below with the
/// tag's version before it builds, and stamps the same version into
/// `Info.plist`, so a downloaded binary always says which release it is.
/// Keep the literal on its own line: the workflow matches it.
enum QuillVersion {
    static let current = "dev" // release-version
}
