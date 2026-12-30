# Homebrew formula for quill's command-line install (#28).
#
#   brew tap gadots/quill https://github.com/gadots/quill
#   brew install gadots/quill/quill
#
# Installs the universal binary from the GitHub release, the same file
# scripts/install uses. After each release, update `url`, `sha256` and
# `version` from the release's quill-macos.tar.gz.sha256 (docs/releasing.md).
class Quill < Formula
  desc "Local meeting recorder and transcriber for macOS: nothing leaves the Mac"
  homepage "https://github.com/gadots/quill"
  url "https://github.com/gadots/quill/releases/download/v0.2.0/quill-macos.tar.gz"
  version "0.2.0"
  sha256 "007e4d5650b8d6bd8e3fc590ff2032b1a17c317412deb92380137d063e80ee47"
  license "MIT"

  depends_on macos: :sequoia

  def install
    bin.install "quill"
  end

  def caveats
    <<~EOS
      Start it with `quill` (the feather appears in the menu bar), or at
      every login with:
        quill install --launch-at-login
      It isn't signed by Apple, so macOS may ask again for Microphone and
      System Audio Recording after an update.
    EOS
  end

  test do
    assert_equal version.to_s, shell_output("#{bin}/quill --version").strip
  end
end
