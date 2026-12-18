# Render with MEMOPIER_REPOSITORY=owner/repository sh tools/package-release.sh VERSION.
class Memopier < Formula
  desc "Local memory and work notes across coding agents"
  homepage "https://github.com/@REPOSITORY@"
  url "https://github.com/@REPOSITORY@/releases/download/v@VERSION@/memopier-@VERSION@-source.tar.gz"
  version "@VERSION@"
  sha256 "@SOURCE_SHA256@"
  license "MIT"

  bottle do
    root_url "https://github.com/@REPOSITORY@/releases/download/v@VERSION@"
    sha256 cellar: :any_skip_relocation, all: "@BOTTLE_SHA256@"
  end

  depends_on macos: :sonoma

  def install
    # Homebrew already sandboxes the build. macOS rejects a second sandbox
    # when SwiftPM compiles Package.swift. The archive has a pinned BuildInfo.
    system "swift", "build", "--disable-sandbox", "-c", "release"
    system "python3", "-B", "tools/runtime_bundle.py", "--bundle", ".build/release/MemoPier_MemoPierKit.bundle"
    libexec.install ".build/release/memopier", ".build/release/memopier-writer",
                    ".build/release/MemoPier_MemoPierKit.bundle"
    bin.install_symlink libexec/"memopier", libexec/"memopier-writer"
    prefix.install "NOTICE"
  end

  test do
    require "tmpdir"

    assert_match "memopier #{version} ", shell_output("#{bin}/memopier --version")
    assert_match version.to_s, shell_output("#{bin}/memopier-writer --version")
    resources = JSON.parse(shell_output("#{bin}/memopier verify-resources"))
    assert_operator resources.fetch("secret_rules"), :>, 0
    assert_equal [9, 7], resources.fetch("tokenizer_counts")
    # Work notes refuse OS temporary roots. Use a private directory in the
    # Homebrew sandbox's writable cache, with automatic cleanup on failure.
    Dir.mktmpdir("memopier-demo-", HOMEBREW_CACHE.to_s) do |home|
      ENV["CFFIXED_USER_HOME"] = home
      assert JSON.parse(shell_output("#{bin}/memopier demo --json")).fetch("ok")
    end
  end
end
